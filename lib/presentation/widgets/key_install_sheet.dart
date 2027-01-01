/// Installs a saved or freshly generated SSH public key into a remote
/// authorized keys file, and optionally verifies key-only login and
/// updates the saved host to select that key.
library;

import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../data/repositories/host_repository.dart';
import '../../data/repositories/key_repository.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../../domain/services/authorized_key_install_service.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/key_service.dart';
import '../../domain/services/monkeymux_service.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/telemetry_service.dart';
import '../../domain/services/tmux_service.dart';
import '../providers/connection_actions.dart';
import '../providers/entity_list_providers.dart';
import 'connection_attempt_dialog.dart';
import 'key_details_sheet.dart' show sshKeyIcon, sshKeyTypeLabel;
import 'public_key_share_sheet.dart';

/// How [KeyInstallSheet] frames the install flow.
enum KeyInstallMode {
  /// Host setup checklist flow that moves a password-login host to key login.
  hostKeyLogin,

  /// Active session flow from the overflow menu: install any key into
  /// the remote account and optionally update the saved host to use it.
  authorizedKey,
}

/// Opens the SSH key install sheet for [host].
///
/// When [session] is supplied (such as from an active terminal session), the
/// key is installed directly over that session without opening a second
/// connection first.
Future<void> showKeyInstallSheet(
  BuildContext context,
  Host host, {
  SshSession? session,
  KeyInstallMode mode = KeyInstallMode.hostKeyLogin,
  bool? requestFocus,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  requestFocus: requestFocus,
  builder: (context) =>
      KeyInstallSheet(host: host, session: session, mode: mode),
);

/// Stages of the install flow, in order.
enum KeyInstallStage {
  /// Creating a new key on this device.
  generate,

  /// Reusing or opening the SSH connection.
  connect,

  /// Appending the key to `authorized_keys`.
  install,

  /// Reconnecting with only the key.
  verify,

  /// Removing the previous entry once the new login works.
  replace,
}

enum _StageState { pending, active, done, failed }

enum _Phase { choose, working, verified, failed, finished }

/// Negative IDs distinguish generation choices from saved keys.
const _generateNewKey = -1;
const _generateHybridKey = -2;

SshKeyType _generationType(int selectedId) => selectedId == _generateHybridKey
    ? SshKeyType.mlDsa44Ed25519
    : SshKeyType.ed25519;

/// Height below which the footer actions scroll with the body so short
/// landscape and propped-fold viewports keep room for the key list.
const _minPinnedFooterHeight = 420.0;

/// Modal bottom sheet body for installing an SSH public key into
/// the remote account and optionally switching the saved host to it.
class KeyInstallSheet extends ConsumerStatefulWidget {
  /// Creates the install flow for [host].
  const KeyInstallSheet({
    required this.host,
    this.session,
    this.mode = KeyInstallMode.hostKeyLogin,
    super.key,
  });

  /// Target host record.
  final Host host;

  /// Live SSH session to install over, if the sheet was opened from an active
  /// session.
  final SshSession? session;

  /// Presentation and host-update mode.
  final KeyInstallMode mode;

  @override
  ConsumerState<KeyInstallSheet> createState() => _KeyInstallSheetState();
}

class _KeyInstallSheetState extends ConsumerState<KeyInstallSheet> {
  int? _selectedKeyId;
  var _updateHostPreference = true;
  int? _replaceForKeyId;
  var _phase = _Phase.choose;
  final _stages = <KeyInstallStage, _StageState>{};
  String? _error;
  String? _errorDetail;
  SshKey? _key;
  ({SshSession session, Host host})? _verifiedLogin;
  AuthorizedKeyInstallOutcome? _outcome;
  var _file = AuthorizedKeyFile.posix;
  var _plannedUpdateHost = true;
  var _hostUpdated = false;
  var _passwordRemoved = false;
  var _savedPasswordPresent = false;
  String? _previousHostKeyName;
  var _busy = false;
  var _sessionMatchesSavedHost = true;
  List<Object>? _lastCheckedMatchSignature;
  var _sessionMatchCheckGeneration = 0;

  @override
  void initState() {
    super.initState();
    _savedPasswordPresent = widget.host.password?.isNotEmpty ?? false;
    final session = widget.session;
    if (session != null) {
      final directMatch = _directSessionMatch(session, widget.host);
      if (directMatch != null) {
        _sessionMatchesSavedHost = directMatch;
      }
      _scheduleSessionMatchCheck(session, widget.host);
    }
  }

  /// Synchronously compares [session] and [host] when neither uses a jump host.
  /// Returns null when a jump chain must be resolved asynchronously.
  static bool? _directSessionMatch(SshSession session, Host host) {
    if (host.jumpHostId != null || session.config.jumpHost != null) {
      return null;
    }
    return session.config.requirePostQuantum == host.requirePostQuantum &&
        session.config.username == host.username &&
        session.config.hostname.toLowerCase() == host.hostname.toLowerCase() &&
        session.config.port == host.port;
  }

  void _scheduleSessionMatchCheck(
    SshSession session,
    Host host, {
    List<Host>? allHosts,
  }) {
    final signature = <Object>[
      session.connectionId,
      (
        host.id,
        host.username,
        host.hostname.toLowerCase(),
        host.port,
        host.jumpHostId,
        host.requirePostQuantum,
      ),
    ];
    if (host.jumpHostId != null && allHosts != null) {
      final byId = {for (final entry in allHosts) entry.id: entry};
      final visited = {host.id};
      for (
        var jumpId = host.jumpHostId;
        jumpId != null && visited.length <= 8;
      ) {
        if (!visited.add(jumpId)) break;
        final jump = byId[jumpId];
        if (jump == null) {
          signature.add(('missing', jumpId));
          break;
        }
        signature.add((
          jump.id,
          jump.username,
          jump.hostname.toLowerCase(),
          jump.port,
          jump.jumpHostId,
          jump.requirePostQuantum,
        ));
        jumpId = jump.jumpHostId;
      }
    }
    if (const ListEquality<Object>().equals(
      _lastCheckedMatchSignature,
      signature,
    )) {
      return;
    }
    _lastCheckedMatchSignature = signature;
    final generation = ++_sessionMatchCheckGeneration;

    final directMatch = _directSessionMatch(session, host);
    if (directMatch != null) {
      _sessionMatchesSavedHost = directMatch;
      return;
    }

    unawaited(() async {
      var matches = false;
      try {
        matches = await ref
            .read(authorizedKeyInstallServiceProvider)
            .sessionMatchesSavedHost(session, host);
      } on Object {
        matches = false;
      }
      if (!mounted || generation != _sessionMatchCheckGeneration) return;
      if (_sessionMatchesSavedHost != matches) {
        setState(() => _sessionMatchesSavedHost = matches);
      }
    }());
  }

  List<SshKey> _usableKeys(List<SshKey> keys) {
    final repository = ref.read(keyRepositoryProvider);
    return keys
        .where(
          (key) =>
              !repository.hasUnreadablePrivateKey(key.id) &&
              !repository.hasUnreadablePassphrase(key.id) &&
              _isInstallable(key),
        )
        .toList(growable: false);
  }

  static bool _isInstallable(SshKey key) {
    try {
      buildAuthorizedKeyLine(key.publicKey);
      return true;
    } on FormatException {
      return false;
    }
  }

  static String _shortKeyType(SshKey key) {
    final label = sshKeyTypeLabel(key);
    return label.startsWith('SSH-') ? label.substring(4) : label;
  }

  static String? _shortFingerprint(SshKey key) {
    var raw = key.fingerprint?.trim();
    if (raw == null || raw.isEmpty) {
      try {
        raw = computeOpenSshPublicKeyFingerprint(key.publicKey);
      } on FormatException {
        return null;
      }
    }
    if (raw.startsWith('SHA256:') && raw.length > 18) {
      final body = raw.substring(7);
      return 'SHA256:${body.substring(0, 6)}…${body.substring(body.length - 4)}';
    }
    return raw;
  }

  static String _formatTargetSubtitle(Host host, SshSession? session) {
    final username = session?.config.username ?? host.username;
    final hostname = session?.config.hostname ?? host.hostname;
    final port = session?.config.port ?? host.port;
    final endpoint = port == 22
        ? '$username@$hostname'
        : '$username@$hostname:$port';
    final label = host.label.trim();
    if (label.isEmpty ||
        label.toLowerCase() == hostname.toLowerCase() ||
        label.toLowerCase() == endpoint.toLowerCase()) {
      return endpoint;
    }
    return '$label · $endpoint';
  }

  int _defaultSelectedKeyId(List<SshKey> usableKeys, Host liveHost) {
    if (usableKeys.isEmpty) return _generateNewKey;
    if (widget.mode == KeyInstallMode.authorizedKey) {
      final current = widget.session?.authenticatedPublicKey;
      final others = usableKeys.where(
        (key) => current == null
            ? key.id != liveHost.keyId
            : !_matchesKey(key, current),
      );
      if (others.isNotEmpty) {
        return others
            .reduce((a, b) => b.createdAt.isAfter(a.createdAt) ? b : a)
            .id;
      }
    }
    // Default to the newest key; people usually reuse the one they just made.
    return usableKeys
        .reduce((a, b) => b.createdAt.isAfter(a.createdAt) ? b : a)
        .id;
  }

  void _selectKey(int id) {
    setState(() {
      _selectedKeyId = id;
      _replaceForKeyId = null;
    });
  }

  void _setStage(KeyInstallStage stage, _StageState state) {
    if (!mounted) return;
    setState(() => _stages[stage] = state);
  }

  void _fail(KeyInstallStage stage, String message, {String? detail}) {
    if (!mounted) return;
    setState(() {
      _stages[stage] = _StageState.failed;
      _error = message;
      _errorDetail = detail;
      _phase = _Phase.failed;
    });
  }

  /// The saved key [_selectedKeyId] names, or null to generate one. A key
  /// this sheet generated on an earlier attempt counts even before the key
  /// list catches up, so Try Again reuses it rather than making another.
  SshKey? _chosenKey(List<SshKey> usableKeys, {int? selectedId}) {
    final id = selectedId ?? _selectedKeyId;
    if (id == null || id < 0) return null;
    final previous = _key;
    return usableKeys.firstWhereOrNull((key) => key.id == id) ??
        (previous?.id == id ? previous : null);
  }

  String _verifyFailureMessage(Host host) {
    if (host.keyId != null) {
      final previousName = _previousHostKeyName;
      if (previousName != null) {
        return 'The server didn’t accept the key on its own, so '
            '${host.label} still uses $previousName.';
      }
      return 'The server didn’t accept the key on its own, so '
          '${host.label} still uses its current key.';
    }
    if (host.password?.isNotEmpty ?? false) {
      return 'The server didn’t accept the key on its own, so the host still '
          'uses the password.';
    }
    return 'The server didn’t accept the key on its own, so ${host.label} '
        'wasn’t changed.';
  }

  /// What the user reads when [stage] throws instead of returning a result.
  String _unexpectedFailure(KeyInstallStage stage, Host host) =>
      switch (stage) {
        KeyInstallStage.generate => 'Couldn’t generate a key.',
        KeyInstallStage.connect => 'Couldn’t connect with the saved login.',
        KeyInstallStage.install =>
          'Couldn’t run the install command on the server.',
        KeyInstallStage.replace =>
          'The new key works and is saved. Couldn’t confirm removal of the '
              'previous key. Check ~/.ssh/authorized_keys on the host.',
        KeyInstallStage.verify =>
          host.keyId != null
              ? 'Couldn’t finish checking the key, so ${host.label} still '
                    'uses its current key.'
              : (host.password?.isNotEmpty ?? false)
              ? 'Couldn’t finish checking the key, so the host still uses '
                    'the password.'
              : 'Couldn’t finish checking the key, so ${host.label} wasn’t '
                    'changed.',
      };

  Future<void> _shareSelectedKey(
    List<SshKey> usableKeys,
    Host liveHost, {
    required int effectiveSelectedId,
    required bool forWindowsHost,
  }) async {
    final chosenKey = _chosenKey(usableKeys, selectedId: effectiveSelectedId);
    if (chosenKey != null) {
      await showPublicKeyShareSheet(
        context,
        chosenKey,
        forWindowsHost: forWindowsHost,
      );
      return;
    }
    setState(() => _busy = true);
    try {
      final generated = await ref
          .read(keyServiceProvider)
          .generateKey(
            name: _generatedKeyName(liveHost.label),
            keyType: _generationType(effectiveSelectedId),
          );
      if (!mounted) return;
      if (generated == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Couldn’t generate a key. Try again.')),
        );
        return;
      }
      setState(() {
        _key = generated;
        _selectedKeyId = generated.id;
      });
      unawaited(
        ref.read(telemetryServiceProvider).logKeyAdded(method: 'generated'),
      );
      await showPublicKeyShareSheet(
        context,
        generated,
        forWindowsHost: forWindowsHost,
      );
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'onboarding.key',
        'share_generate_failed',
        fields: {'hostId': liveHost.id, 'errorType': error.runtimeType},
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Couldn’t generate a key. Try again.')),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirmAdministratorAccess(SshKey key) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Authorize all administrators?'),
          content: Text(
            'Windows uses a shared file on this host. Adding ${key.name} to '
            '${AuthorizedKeyFile.administrators.path} allows anyone with the '
            'private key to sign in as any administrator on this host.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Add Key'),
            ),
          ],
        ),
      ) ??
      false;

  bool _isLiveSessionDisconnected(SshSession session) {
    final trackedState = ref.read(activeSessionsProvider)[session.connectionId];
    return trackedState != null
        ? trackedState != SshConnectionState.connected
        : ref.read(sshServiceProvider).getSession(session.connectionId) == null;
  }

  Future<void> _start(
    List<SshKey> usableKeys,
    Host liveHost, {
    required bool updateHost,
    required int effectiveSelectedId,
    bool replace = false,
  }) async {
    final chosenKey = _chosenKey(usableKeys, selectedId: effectiveSelectedId);
    final generate = chosenKey == null;
    final liveSession = widget.session;
    final previousKeyName = liveHost.keyId == null
        ? null
        : usableKeys.firstWhereOrNull((key) => key.id == liveHost.keyId)?.name;

    setState(() {
      _phase = _Phase.working;
      _error = null;
      _errorDetail = null;
      _outcome = null;
      _file = (liveSession?.remoteIsWindows ?? false)
          ? AuthorizedKeyFile.windows
          : AuthorizedKeyFile.posix;
      _plannedUpdateHost = updateHost;
      _replaceForKeyId = null;
      _hostUpdated = false;
      _verifiedLogin = null;
      _passwordRemoved = false;
      _savedPasswordPresent = liveHost.password?.isNotEmpty ?? false;
      _previousHostKeyName = previousKeyName;
      _stages
        ..clear()
        ..addAll({
          if (generate) KeyInstallStage.generate: _StageState.pending,
          if (liveSession == null) KeyInstallStage.connect: _StageState.pending,
          KeyInstallStage.install: _StageState.pending,
          if (updateHost) KeyInstallStage.verify: _StageState.pending,
          if (replace) KeyInstallStage.replace: _StageState.pending,
        });
    });

    final hostId = liveHost.id;
    final service = ref.read(authorizedKeyInstallServiceProvider);
    final hosts = ref.read(hostRepositoryProvider);
    final sshService = ref.read(sshServiceProvider);
    final tmuxService = ref.read(tmuxServiceProvider);
    final monkeyMuxService = ref.read(monkeyMuxServiceProvider);
    final sessions = ref.read(activeSessionsProvider.notifier);
    int? openedConnectionId;
    var activeHost = liveHost;
    // The stage running now, so an unexpected error marks the right row.
    var stage = generate
        ? KeyInstallStage.generate
        : (liveSession == null
              ? KeyInstallStage.connect
              : KeyInstallStage.install);

    DiagnosticsLogService.instance.info(
      'onboarding.key',
      'flow_started',
      fields: {
        'hostId': hostId,
        'generatesKey': generate,
        'updateHost': updateHost,
        'mode': widget.mode.name,
        'usesLiveSession': liveSession != null,
      },
    );
    try {
      if (liveSession != null && _isLiveSessionDisconnected(liveSession)) {
        _fail(
          KeyInstallStage.install,
          'Connection closed. Reconnect before installing an authorized key.',
        );
        return;
      }

      final SshKey key;
      if (chosenKey == null) {
        _setStage(KeyInstallStage.generate, _StageState.active);
        final generated = await ref
            .read(keyServiceProvider)
            .generateKey(
              name: _generatedKeyName(liveHost.label),
              keyType: _generationType(effectiveSelectedId),
            );
        if (generated == null) {
          _fail(KeyInstallStage.generate, 'Couldn’t generate a key.');
          return;
        }
        key = generated;
        // A retry after a later stage fails reuses this key.
        if (mounted) setState(() => _selectedKeyId = generated.id);
        unawaited(
          ref.read(telemetryServiceProvider).logKeyAdded(method: 'generated'),
        );
        _setStage(KeyInstallStage.generate, _StageState.done);
      } else {
        key = chosenKey;
      }
      _key = key;
      if (!mounted) return;

      SshSession session;
      Host? savedHost;
      if (liveSession != null) {
        session = liveSession;
        if (updateHost) {
          stage = KeyInstallStage.install;
          savedHost = await hosts.getById(hostId);
          if (savedHost == null) {
            _fail(KeyInstallStage.install, 'This saved host no longer exists.');
            return;
          }
          activeHost = savedHost;
          final matches = await service.sessionMatchesSavedHost(
            session,
            savedHost,
          );
          if (!matches) {
            if (mounted) setState(() => _sessionMatchesSavedHost = false);
            _fail(
              KeyInstallStage.install,
              'Host login settings changed since connecting, so '
              '${savedHost.label} wasn’t updated.',
            );
            return;
          }
        }
      } else {
        stage = KeyInstallStage.connect;
        _setStage(KeyInstallStage.connect, _StageState.active);
        // Install and verify against the host as it is saved now. An open
        // session from before the host was edited may be logged in to another
        // account or through other jump hosts, so only a matching one is
        // reused.
        savedHost = await hosts.getById(hostId);
        if (savedHost == null) {
          _fail(KeyInstallStage.connect, 'This saved host no longer exists.');
          return;
        }
        activeHost = savedHost;
        var resolvedSession = await service.reusableSessionFor(
          savedHost,
          sshService.getSessionsForHost(hostId),
        );
        if (resolvedSession == null) {
          if (!mounted) return;
          final connection = await connectToHostWithProgressDialog(
            context,
            ref,
            savedHost,
          );
          final connectionId = connection.connectionId;
          if (!connection.success || connectionId == null) {
            _fail(
              KeyInstallStage.connect,
              connection.error ?? 'Couldn’t connect with the saved login.',
            );
            return;
          }
          openedConnectionId = connectionId;
          resolvedSession = sshService.getSession(connectionId);
          if (resolvedSession == null) {
            _fail(KeyInstallStage.connect, 'The connection closed.');
            return;
          }
        }
        session = resolvedSession;
        if (session.remoteIsWindows) _file = AuthorizedKeyFile.windows;
        _setStage(KeyInstallStage.connect, _StageState.done);
      }

      stage = KeyInstallStage.install;
      _setStage(KeyInstallStage.install, _StageState.active);
      var outcome = replace
          ? await service.replaceConnectionKey(session, key, verified: false)
          : await service.installKey(session, key);
      if (_file == AuthorizedKeyFile.windows &&
          outcome == AuthorizedKeyInstallOutcome.confirmAdministrators) {
        if (!mounted) return;
        _setStage(KeyInstallStage.install, _StageState.pending);
        final confirmed = await _confirmAdministratorAccess(key);
        if (!mounted) return;
        if (!confirmed) {
          setState(() => _phase = _Phase.choose);
          return;
        }
        _setStage(KeyInstallStage.install, _StageState.active);
        _file = AuthorizedKeyFile.administrators;
        outcome = await service.installKey(
          session,
          key,
          forAdministrators: true,
        );
      }
      _outcome = outcome;
      if (!authorizedKeyInstallSucceeded(outcome)) {
        _fail(
          KeyInstallStage.install,
          describeAuthorizedKeyInstallOutcome(outcome, file: _file),
        );
        return;
      }
      _setStage(KeyInstallStage.install, _StageState.done);

      if (!updateHost) {
        if (!mounted) return;
        setState(() {
          _hostUpdated = false;
          _phase = _Phase.finished;
        });
        return;
      }

      stage = KeyInstallStage.verify;
      _setStage(KeyInstallStage.verify, _StageState.active);
      final targetHost = savedHost ?? activeHost;
      final verification = await service.verifyKeyOnlyLogin(
        session,
        key,
        savedHost: targetHost,
      );
      if (!verification.success) {
        _fail(
          KeyInstallStage.verify,
          replace
              ? 'Couldn’t verify the new key. Both keys remain in '
                    '~/.ssh/authorized_keys.'
              : _verifyFailureMessage(targetHost),
          detail: verification.error,
        );
        return;
      }
      if (!await service.switchHostToKey(session, targetHost, key)) {
        _fail(
          stage,
          replace
              ? 'The host or key changed. The previous key wasn’t removed.'
              : 'The host or key changed. Sign-in settings weren’t updated.',
        );
        return;
      }
      _setStage(KeyInstallStage.verify, _StageState.done);
      if (replace) {
        stage = KeyInstallStage.replace;
        _setStage(stage, _StageState.active);
        _outcome = await service.replaceConnectionKey(
          session,
          key,
          verified: true,
        );
        if (_outcome != AuthorizedKeyInstallOutcome.replaced) {
          _fail(stage, _unexpectedFailure(stage, targetHost));
          return;
        }
        _setStage(stage, _StageState.done);
      }
      final hasSavedPassword = targetHost.password?.isNotEmpty ?? false;
      if (!mounted) return;
      setState(() {
        _hostUpdated = true;
        _verifiedLogin = (session: session, host: targetHost);
        _savedPasswordPresent = hasSavedPassword;
        _phase = hasSavedPassword ? _Phase.verified : _Phase.finished;
      });
      // dartssh2's SSHError types are neither Exception nor Error, and a
      // write to a closed channel throws StateError. Whatever escapes, the
      // sheet must show it and offer Try Again rather than sit on "working".
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'onboarding.key',
        'flow_failed',
        fields: {
          'hostId': hostId,
          'stage': stage.name,
          'errorType': error.runtimeType,
        },
      );
      _fail(stage, _unexpectedFailure(stage, activeHost));
    } finally {
      if (openedConnectionId != null) {
        unawaited(
          disconnectAndClearMuxCaches(
            openedConnectionId,
            tmuxService: tmuxService,
            monkeyMuxService: monkeyMuxService,
            sessions: sessions,
          ),
        );
      }
    }
  }

  Future<void> _finish({required bool removePassword}) async {
    final key = _key;
    if (key == null) return;
    setState(() => _busy = true);
    try {
      if (removePassword) {
        final login = _verifiedLogin!;
        final saved = await ref
            .read(authorizedKeyInstallServiceProvider)
            .switchHostToKey(
              login.session,
              login.host,
              key,
              removePassword: true,
            );
        if (!saved) {
          _fail(
            KeyInstallStage.verify,
            'The host or key changed. The password wasn’t removed.',
          );
          return;
        }
      }
      if (!mounted) return;
      setState(() {
        _passwordRemoved = removePassword;
        _phase = _Phase.finished;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static String _generatedKeyName(String hostLabel) {
    final name = 'MonkeySSH key for $hostLabel';
    return name.length <= 255 ? name : name.substring(0, 255);
  }

  @override
  Widget build(BuildContext context) {
    final liveHost =
        ref.watch(hostByIdProvider(widget.host.id)).asData?.value ??
        widget.host;
    final liveSession = widget.session;
    final allHosts = liveSession != null && liveHost.jumpHostId != null
        ? ref.watch(allHostsProvider).asData?.value
        : null;
    if (liveSession != null) {
      _scheduleSessionMatchCheck(liveSession, liveHost, allHosts: allHosts);
    }

    final trackedState = liveSession == null
        ? null
        : ref.watch(
            activeSessionsProvider.select(
              (states) => states[liveSession.connectionId],
            ),
          );
    final isLiveSessionDisconnected =
        liveSession != null &&
        (trackedState != null
            ? trackedState != SshConnectionState.connected
            : ref
                      .read(sshServiceProvider)
                      .getSession(liveSession.connectionId) ==
                  null);
    final isRemoteWindows = liveSession?.remoteIsWindows ?? false;

    final keysAsync = ref.watch(allKeysProvider);
    final allRawKeys = keysAsync.asData?.value ?? const <SshKey>[];
    final keys = _usableKeys(allRawKeys);
    final keysLoading = keysAsync.isLoading && !keysAsync.hasValue;
    final keysError = keysAsync.hasError && !keysAsync.hasValue;

    final effectiveSelectedId = _resolveSelectedKeyId(keys, liveHost);
    final selectedKey = _chosenKey(keys, selectedId: effectiveSelectedId);
    final currentHostKey = liveHost.keyId == null
        ? null
        : allRawKeys.firstWhereOrNull((key) => key.id == liveHost.keyId);
    final isAlreadyHostKey =
        selectedKey != null && liveHost.keyId == selectedKey.id;
    final canUpdateHost =
        !isAlreadyHostKey && (liveSession == null || _sessionMatchesSavedHost);
    final effectiveUpdateHost =
        widget.mode == KeyInstallMode.hostKeyLogin ||
        (canUpdateHost && _updateHostPreference);

    final sheetTitle = widget.mode == KeyInstallMode.authorizedKey
        ? 'Install Authorized Key'
        : 'Key Login';
    final targetSubtitle = _formatTargetSubtitle(liveHost, liveSession);
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    final maxHeight = MediaQuery.sizeOf(context).height * 0.88;

    final (bodyChildren, footer) = switch (_phase) {
      _Phase.choose => _buildChoose(
        context,
        liveHost: liveHost,
        keys: keys,
        keysLoading: keysLoading,
        keysError: keysError,
        effectiveSelectedId: effectiveSelectedId,
        selectedKey: selectedKey,
        currentHostKey: currentHostKey,
        isAlreadyHostKey: isAlreadyHostKey,
        effectiveUpdateHost: effectiveUpdateHost,
        isLiveSessionDisconnected: isLiveSessionDisconnected,
        isRemoteWindows: isRemoteWindows,
      ),
      _Phase.working || _Phase.failed => _buildProgress(
        context,
        liveHost: liveHost,
        reducedMotion: reducedMotion,
        isLiveSessionDisconnected: isLiveSessionDisconnected,
      ),
      _Phase.verified => _buildVerified(
        context,
        liveHost: liveHost,
        reducedMotion: reducedMotion,
      ),
      _Phase.finished => _buildFinished(
        context,
        liveHost: liveHost,
        currentHostKey: currentHostKey,
      ),
    };

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: LayoutBuilder(
        builder: (context, bounds) {
          final pinFooter =
              footer != null &&
              (!bounds.hasBoundedHeight ||
                  bounds.maxHeight >= _minPinnedFooterHeight);
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _SheetHeader(
                title: sheetTitle,
                subtitle: targetSubtitle,
                onClose: () => Navigator.of(context).maybePop(),
              ),
              const Divider(height: 1),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(FluttyTheme.spacingMd),
                  child: AnimatedSwitcher(
                    duration: reducedMotion
                        ? Duration.zero
                        : const Duration(milliseconds: 150),
                    switchInCurve: Curves.easeOut,
                    switchOutCurve: Curves.easeOut,
                    child: Column(
                      key: ValueKey(_phase),
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        ...bodyChildren,
                        if (footer != null && !pinFooter) ...[
                          const SizedBox(height: FluttyTheme.spacingMd),
                          footer,
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              if (pinFooter) ...[
                const Divider(height: 1),
                SafeArea(
                  top: false,
                  minimum: const EdgeInsets.fromLTRB(
                    FluttyTheme.spacingMd,
                    12,
                    FluttyTheme.spacingMd,
                    FluttyTheme.spacingMd,
                  ),
                  child: footer,
                ),
              ] else
                const SafeArea(top: false, child: SizedBox.shrink()),
            ],
          );
        },
      ),
    );
  }

  int _resolveSelectedKeyId(List<SshKey> usableKeys, Host liveHost) {
    final current = _selectedKeyId;
    if (current != null &&
        (current == _generateNewKey ||
            current == _generateHybridKey ||
            usableKeys.any((key) => key.id == current) ||
            _key?.id == current)) {
      return current;
    }
    return _defaultSelectedKeyId(usableKeys, liveHost);
  }

  (List<Widget>, Widget?) _buildChoose(
    BuildContext context, {
    required Host liveHost,
    required List<SshKey> keys,
    required bool keysLoading,
    required bool keysError,
    required int effectiveSelectedId,
    required SshKey? selectedKey,
    required SshKey? currentHostKey,
    required bool isAlreadyHostKey,
    required bool effectiveUpdateHost,
    required bool isLiveSessionDisconnected,
    required bool isRemoteWindows,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final usesSavedPassword = liveHost.password?.isNotEmpty ?? false;
    final displayKeys = keys.reversed.toList(growable: false);
    final connectionKey = widget.session?.authenticatedPublicKey;
    final canReplace =
        widget.mode == KeyInstallMode.authorizedKey &&
        connectionKey != null &&
        !keysLoading &&
        !isRemoteWindows &&
        !isLiveSessionDisconnected &&
        _sessionMatchesSavedHost &&
        (effectiveUpdateHost || isAlreadyHostKey) &&
        (selectedKey == null || !_matchesKey(selectedKey, connectionKey));
    final replace = canReplace && _replaceForKeyId == effectiveSelectedId;
    final previousName = canReplace
        ? keys
                  .firstWhereOrNull((key) => _matchesKey(key, connectionKey))
                  ?.name ??
              computeOpenSshPublicKeyFingerprint(connectionKey)
        : null;

    final body = <Widget>[
      if (isLiveSessionDisconnected) ...[
        const _StatusBanner(
          icon: Icons.link_off_rounded,
          tone: _BannerTone.error,
          message:
              'Connection closed. Reconnect before installing an authorized '
              'key.',
        ),
        const SizedBox(height: FluttyTheme.spacingMd),
      ] else if (isRemoteWindows) ...[
        Text(
          'Adds a public key to your Windows account. If OpenSSH uses a '
          'shared file for administrators, you’ll be asked before adding it.',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: FluttyTheme.spacingMd),
      ] else ...[
        _buildIntroCopy(context, replace: replace),
        const SizedBox(height: FluttyTheme.spacingMd),
      ],
      const _SectionLabel('public key'),
      const SizedBox(height: FluttyTheme.spacingSm),
      if (keysLoading)
        const _GroupedSurface(child: _KeyListSkeleton())
      else ...[
        if (keysError) ...[
          _StatusBanner(
            icon: Icons.warning_amber_rounded,
            tone: _BannerTone.warning,
            message:
                'Couldn’t load saved keys. You can still generate a new '
                'key below.',
            actionLabel: 'Retry',
            onAction: () => ref.invalidate(allKeysProvider),
          ),
          const SizedBox(height: FluttyTheme.spacingSm),
        ],
        _GroupedSurface(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var index = 0; index < displayKeys.length; index++) ...[
                _KeyOptionRow(
                  icon: sshKeyIcon(displayKeys[index].keyType),
                  title: displayKeys[index].name,
                  subtitle: _formatKeyMetadata(displayKeys[index]),
                  badge: liveHost.keyId == displayKeys[index].id
                      ? 'current'
                      : null,
                  selected: effectiveSelectedId == displayKeys[index].id,
                  onTap: () => _selectKey(displayKeys[index].id),
                ),
                Divider(
                  height: 1,
                  indent:
                      effectiveSelectedId == displayKeys[index].id ||
                          (index + 1 < displayKeys.length
                              ? effectiveSelectedId == displayKeys[index + 1].id
                              : effectiveSelectedId == _generateNewKey)
                      ? 0
                      : FluttyTheme.spacingMd,
                  endIndent:
                      effectiveSelectedId == displayKeys[index].id ||
                          (index + 1 < displayKeys.length
                              ? effectiveSelectedId == displayKeys[index + 1].id
                              : effectiveSelectedId == _generateNewKey)
                      ? 0
                      : FluttyTheme.spacingMd,
                  color: colorScheme.outlineVariant,
                ),
              ],
              _KeyOptionRow(
                icon: Icons.add_circle_outline_rounded,
                title: 'Generate a new Ed25519 key',
                subtitle: 'Stored on this device only.',
                subtitleIsMono: false,
                selected: effectiveSelectedId == _generateNewKey,
                onTap: () => _selectKey(_generateNewKey),
              ),
              Divider(height: 1, color: colorScheme.outlineVariant),
              _KeyOptionRow(
                icon: Icons.add_circle_outline_rounded,
                title: 'Generate a post-quantum key',
                subtitle: 'ML-DSA-44 + Ed25519 · OpenSSH 10.6+',
                subtitleIsMono: false,
                selected: effectiveSelectedId == _generateHybridKey,
                onTap: () => _selectKey(_generateHybridKey),
              ),
            ],
          ),
        ),
      ],
      if (isRemoteWindows)
        TextButton.icon(
          onPressed: keysLoading || _busy
              ? null
              : () => unawaited(
                  _shareSelectedKey(
                    keys,
                    liveHost,
                    effectiveSelectedId: effectiveSelectedId,
                    forWindowsHost: true,
                  ),
                ),
          icon: const Icon(Icons.qr_code_2),
          label: Text(
            selectedKey == null ? 'Generate & Share Key' : 'Share Public Key',
          ),
        ),
      if (widget.mode == KeyInstallMode.authorizedKey) ...[
        const SizedBox(height: FluttyTheme.spacingMd),
        const _SectionLabel('host sign-in'),
        const SizedBox(height: FluttyTheme.spacingSm),
        _buildHostUpdateCard(
          context,
          liveHost: liveHost,
          currentHostKey: currentHostKey,
          isAlreadyHostKey: isAlreadyHostKey,
          usesSavedPassword: usesSavedPassword,
          isLiveSessionDisconnected: isLiveSessionDisconnected,
        ),
        if (canReplace) ...[
          const SizedBox(height: FluttyTheme.spacingSm),
          _buildSignInSwitch(
            context,
            key: const Key('key-install-replace-switch'),
            title: 'Replace connection key',
            subtitle:
                'After verification, remove $previousName from this account. '
                'Other devices using it may lose access.',
            value: replace,
            onChanged: (value) => setState(() {
              _replaceForKeyId = value ? effectiveSelectedId : null;
            }),
          ),
        ],
      ],
    ];

    final actionLabel = replace
        ? 'Replace & Use Key'
        : widget.mode == KeyInstallMode.hostKeyLogin
        ? 'Install Key'
        : (effectiveUpdateHost ? 'Install & Use Key' : 'Install Key');
    final footer = FilledButton.icon(
      onPressed: keysLoading || isLiveSessionDisconnected || _busy
          ? null
          : () => unawaited(
              _start(
                keys,
                liveHost,
                updateHost: effectiveUpdateHost || replace,
                replace: replace,
                effectiveSelectedId: effectiveSelectedId,
              ),
            ),
      icon: const Icon(Icons.vpn_key_outlined),
      label: Text(actionLabel),
    );

    return (body, footer);
  }

  static bool _matchesKey(SshKey key, String publicKey) =>
      key.publicKey.trim().split(RegExp(r'\s+')).take(2).join(' ') == publicKey;

  Widget _buildIntroCopy(BuildContext context, {required bool replace}) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final monoSpan = TextSpan(
      text: '~/\u2060.ssh/\u2060authorized_keys',
      style: FluttyTheme.monoStyle.copyWith(
        fontSize: 13,
        color: colorScheme.onSurface,
      ),
    );
    return Text.rich(
      TextSpan(
        children: widget.mode == KeyInstallMode.authorizedKey
            ? [
                if (replace) ...[
                  const TextSpan(
                    text: 'Replaces the key used for this connection in ',
                  ),
                  monoSpan,
                  const TextSpan(text: ' after testing the new key.'),
                ] else ...[
                  const TextSpan(text: 'Appends a public key to '),
                  monoSpan,
                  const TextSpan(text: ' without changing existing entries.'),
                ],
              ]
            : [
                const TextSpan(
                  text:
                      'MonkeySSH adds a public key to this host, then '
                      'reconnects with only the key to '
                      'check it works. The saved password stays until you '
                      'choose to remove it.',
                ),
              ],
      ),
      style: theme.textTheme.bodyMedium?.copyWith(
        color: colorScheme.onSurfaceVariant,
      ),
    );
  }

  static String _formatKeyMetadata(SshKey key) {
    final typeLabel = _shortKeyType(key);
    final fp = _shortFingerprint(key);
    return fp == null ? typeLabel : '$typeLabel · $fp';
  }

  Widget _buildHostUpdateCard(
    BuildContext context, {
    required Host liveHost,
    required SshKey? currentHostKey,
    required bool isAlreadyHostKey,
    required bool usesSavedPassword,
    required bool isLiveSessionDisconnected,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    if (isAlreadyHostKey) {
      return _GroupedSurface(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Icon(
                  Icons.check_circle_outline_rounded,
                  size: 20,
                  color: colorScheme.onPrimaryContainer,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Already selected on ${liveHost.label}',
                      style: FluttyTheme.itemTitle(
                        theme,
                        background: colorScheme.surfaceContainerHighest,
                        fontSize: 15,
                        selected: true,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Installing ensures this key is authorized on the host.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (widget.session != null && !_sessionMatchesSavedHost) {
      return _StatusBanner(
        icon: Icons.info_outline_rounded,
        tone: _BannerTone.warning,
        message:
            'Host login settings changed since connecting. The key will be '
            'added to this session’s account without updating '
            '${liveHost.label}.',
      );
    }

    final String subtitle;
    if (_updateHostPreference) {
      if (currentHostKey != null) {
        subtitle =
            'Verifies key-only sign-in, then switches from '
            '${currentHostKey.name}.';
      } else if (usesSavedPassword) {
        subtitle =
            'Verifies key-only sign-in before switching. Your saved password '
            'stays until you remove it.';
      } else {
        subtitle =
            'Verifies key-only sign-in, then selects this key for future '
            'connections.';
      }
    } else {
      if (currentHostKey != null) {
        subtitle =
            'Adds to authorized_keys only. ${liveHost.label} keeps using '
            '${currentHostKey.name}.';
      } else if (usesSavedPassword) {
        subtitle =
            'Adds to authorized_keys only. ${liveHost.label} keeps using its '
            'saved password.';
      } else {
        subtitle =
            'Adds to authorized_keys only without changing ${liveHost.label}.';
      }
    }

    return _buildSignInSwitch(
      context,
      key: const Key('key-install-update-host-switch'),
      title: 'Use this key for ${liveHost.label}',
      subtitle: subtitle,
      value: _updateHostPreference,
      onChanged: isLiveSessionDisconnected
          ? null
          : (value) => setState(() {
              _updateHostPreference = value;
              _replaceForKeyId = null;
            }),
    );
  }

  Widget _buildSignInSwitch(
    BuildContext context, {
    required Key key,
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool>? onChanged,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return _GroupedSurface(
      child: SwitchListTile.adaptive(
        key: key,
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
        title: Text(
          title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: FluttyTheme.itemTitle(
            theme,
            background: colorScheme.surfaceContainerHighest,
            fontSize: 15,
            selected: true,
          ),
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text(
            subtitle,
            style: theme.textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        value: value,
        onChanged: onChanged,
      ),
    );
  }

  (List<Widget>, Widget?) _buildProgress(
    BuildContext context, {
    required Host liveHost,
    required bool reducedMotion,
    required bool isLiveSessionDisconnected,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final error = _error;
    final detail = _errorDetail;
    final key = _key;

    final body = <Widget>[
      if (key != null) ...[
        _SelectedKeyStrip(sshKey: key),
        const SizedBox(height: FluttyTheme.spacingMd),
      ],
      _StageListCard(stages: _stages, reducedMotion: reducedMotion),
      if (error != null) ...[
        const SizedBox(height: FluttyTheme.spacingMd),
        DecoratedBox(
          decoration: BoxDecoration(
            color: colorScheme.errorContainer,
            borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
            border: Border.all(color: colorScheme.outlineVariant),
          ),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.error_outline_rounded,
                  size: 20,
                  color: colorScheme.onErrorContainer,
                ),
                const SizedBox(width: FluttyTheme.spacingSm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        error,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: legibleColor(
                            colorScheme.onSurface,
                            background: colorScheme.errorContainer,
                          ),
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      // What the server or SSH library said, kept apart and
                      // quieter so the sentence above reads on its own.
                      if (detail != null && detail.trim().isNotEmpty) ...[
                        const SizedBox(height: FluttyTheme.spacingXs),
                        Text(
                          detail.trim(),
                          style: FluttyTheme.monoStyle.copyWith(
                            fontSize: 12,
                            color: colorScheme.onErrorContainer,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    ];

    if (error == null) {
      return (body, null);
    }

    final footer = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_stages.containsKey(KeyInstallStage.replace)) ...[
          OutlinedButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Close'),
          ),
          const SizedBox(height: FluttyTheme.spacingSm),
        ] else if (_outcome == AuthorizedKeyInstallOutcome.restrictedCopy) ...[
          // Adding the same restricted key by hand can't help; a fresh key can.
          OutlinedButton.icon(
            onPressed: isLiveSessionDisconnected
                ? null
                : () {
                    final choice = key?.keyType == 'ssh-mldsa44-ed25519'
                        ? _generateHybridKey
                        : _generateNewKey;
                    setState(() => _selectedKeyId = choice);
                    unawaited(
                      _start(
                        const [],
                        liveHost,
                        updateHost: _plannedUpdateHost,
                        effectiveSelectedId: choice,
                      ),
                    );
                  },
            icon: const Icon(Icons.enhanced_encryption_outlined),
            label: const Text('Generate a New Key'),
          ),
          const SizedBox(height: FluttyTheme.spacingSm),
        ] else if (key != null) ...[
          OutlinedButton.icon(
            onPressed: () => showPublicKeyShareSheet(
              context,
              key,
              forWindowsHost: _file != AuthorizedKeyFile.posix,
            ),
            icon: const Icon(Icons.qr_code_2),
            label: const Text('Add the Key by Hand'),
          ),
          const SizedBox(height: FluttyTheme.spacingSm),
        ],
        FilledButton(
          onPressed: () => setState(() => _phase = _Phase.choose),
          child: const Text('Try Again'),
        ),
      ],
    );

    return (body, footer);
  }

  (List<Widget>, Widget?) _buildVerified(
    BuildContext context, {
    required Host liveHost,
    required bool reducedMotion,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final key = _key;

    final body = <Widget>[
      if (key != null) ...[
        _SelectedKeyStrip(sshKey: key),
        const SizedBox(height: FluttyTheme.spacingMd),
      ],
      _StageListCard(stages: _stages, reducedMotion: reducedMotion),
      const SizedBox(height: FluttyTheme.spacingMd),
      _GroupedSurface(
        child: Padding(
          padding: const EdgeInsets.all(FluttyTheme.spacingMd),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Remove the saved password?',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: FluttyTheme.spacingXs),
              Text(
                'Key login works. Without the saved password, MonkeySSH signs '
                'in to ${liveHost.label} with ${key?.name ?? 'the key'} only.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    ];

    final footer = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FilledButton(
          onPressed: _busy
              ? null
              : () => unawaited(_finish(removePassword: true)),
          child: const Text('Remove Password'),
        ),
        const SizedBox(height: FluttyTheme.spacingSm),
        OutlinedButton(
          onPressed: _busy
              ? null
              : () => unawaited(_finish(removePassword: false)),
          child: const Text('Keep Password'),
        ),
      ],
    );

    return (body, footer);
  }

  (List<Widget>, Widget?) _buildFinished(
    BuildContext context, {
    required Host liveHost,
    required SshKey? currentHostKey,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final key = _key;
    final keyName = key?.name ?? 'the key';
    final alreadyPresent =
        _outcome == AuthorizedKeyInstallOutcome.alreadyPresent;

    final String headline;
    final String detail;
    if (_hostUpdated) {
      headline = 'This host now signs in with $keyName.';
      detail = _passwordRemoved || !_savedPasswordPresent
          ? 'No password is saved for it.'
          : 'The saved password is kept as a fallback.';
    } else {
      headline = alreadyPresent
          ? '$keyName is already authorized.'
          : _file == AuthorizedKeyFile.administrators
          ? '$keyName added for all administrators.'
          : '$keyName added to authorized_keys.';
      if (liveHost.keyId == key?.id) {
        detail = '${liveHost.label} is already configured to use this key.';
      } else if (currentHostKey != null) {
        detail =
            '${liveHost.label} still signs in with ${currentHostKey.name}.';
      } else if (_savedPasswordPresent) {
        detail = '${liveHost.label} still signs in with its saved password.';
      } else {
        detail = '${liveHost.label}’s sign-in settings weren’t changed.';
      }
    }

    final body = <Widget>[
      if (key != null) ...[
        _SelectedKeyStrip(sshKey: key),
        const SizedBox(height: FluttyTheme.spacingMd),
      ],
      DecoratedBox(
        decoration: BoxDecoration(
          color: colorScheme.primaryContainer,
          borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
          border: Border.all(color: colorScheme.outlineVariant),
        ),
        child: Padding(
          padding: const EdgeInsets.all(FluttyTheme.spacingMd),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  Icons.check_circle_rounded,
                  size: 22,
                  color: colorScheme.onPrimaryContainer,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      headline,
                      style: theme.textTheme.titleMedium?.copyWith(
                        color: legibleColor(
                          colorScheme.onSurface,
                          background: colorScheme.primaryContainer,
                        ),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: FluttyTheme.spacingXs),
                    Text(
                      detail,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: legibleColor(
                          colorScheme.onSurfaceVariant,
                          background: colorScheme.primaryContainer,
                        ),
                      ),
                    ),
                    const SizedBox(height: FluttyTheme.spacingSm),
                    Text(
                      _outcome == AuthorizedKeyInstallOutcome.replaced
                          ? 'replaced key in ~/.ssh/authorized_keys'
                          : alreadyPresent
                          ? 'already in ${_file.path}'
                          : 'added to ${_file.path}',
                      style: FluttyTheme.monoStyle.copyWith(
                        fontSize: 12,
                        color: colorScheme.onPrimaryContainer,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    ];

    final footer = FilledButton(
      onPressed: () => Navigator.of(context).pop(),
      child: const Text('Done'),
    );

    return (body, footer);
  }
}

class _SheetHeader extends StatelessWidget {
  const _SheetHeader({
    required this.title,
    required this.subtitle,
    required this.onClose,
  });

  final String title;
  final String subtitle;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        FluttyTheme.spacingMd,
        0,
        FluttyTheme.spacingSm,
        12,
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: FluttyTheme.displayMono(
                    fontSize: 18,
                    color: colorScheme.onSurface,
                  ),
                ),
                const SizedBox(height: FluttyTheme.spacingXs),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: FluttyTheme.monoStyle.copyWith(
                    fontSize: 12,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
            onPressed: onClose,
            icon: const Icon(Icons.close),
          ),
        ],
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Semantics(
    header: true,
    child: Text(
      text,
      style: FluttyTheme.displayMono(
        fontSize: 12,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
        letterSpacing: 0.2,
      ),
    ),
  );
}

class _GroupedSurface extends StatelessWidget {
  const _GroupedSurface({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Material(
      color: colorScheme.surfaceContainerHighest,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
        side: BorderSide(color: colorScheme.outline),
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }
}

class _KeyOptionRow extends StatelessWidget {
  const _KeyOptionRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
    this.badge,
    this.subtitleIsMono = true,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String? badge;
  final bool selected;
  final bool subtitleIsMono;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final rowBackground = selected
        ? colorScheme.primaryContainer
        : colorScheme.surfaceContainerHighest;
    final foreground = selected
        ? colorScheme.onPrimaryContainer
        : colorScheme.onSurfaceVariant;

    return Semantics(
      button: true,
      selected: selected,
      inMutuallyExclusiveGroup: true,
      label: badge == null ? '$title, $subtitle' : '$title ($badge), $subtitle',
      child: Material(
        color: selected ? colorScheme.primaryContainer : Colors.transparent,
        child: InkWell(
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 56),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: [
                  Icon(icon, size: 20, color: foreground),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: FluttyTheme.itemTitle(
                                theme,
                                background: rowBackground,
                                fontSize: 15,
                                selected: selected,
                              ),
                            ),
                            if (badge != null)
                              DecoratedBox(
                                decoration: BoxDecoration(
                                  color: selected
                                      ? colorScheme.surface.withAlpha(180)
                                      : colorScheme.surfaceContainerHigh,
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(
                                    color: colorScheme.outlineVariant,
                                  ),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 1.5,
                                  ),
                                  child: Text(
                                    badge!,
                                    style: FluttyTheme.displayMono(
                                      fontSize: 10,
                                      color: foreground,
                                      letterSpacing: 0.1,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: subtitleIsMono
                              ? FluttyTheme.monoStyle.copyWith(
                                  fontSize: 11.5,
                                  color: foreground,
                                )
                              : theme.textTheme.bodySmall?.copyWith(
                                  color: foreground,
                                ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  ExcludeSemantics(
                    child: Icon(
                      selected
                          ? Icons.check_circle_rounded
                          : Icons.radio_button_unchecked,
                      size: 20,
                      color: selected
                          ? colorScheme.onPrimaryContainer
                          : colorScheme.outline,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _KeyListSkeleton extends StatelessWidget {
  const _KeyListSkeleton();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final fill = colorScheme.onSurface.withAlpha(20);
    Widget row(double widthFactor) => ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 56),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                color: fill,
                borderRadius: BorderRadius.circular(6),
              ),
              child: const SizedBox.square(dimension: 20),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: widthFactor,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: fill,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: const SizedBox(height: 12),
                    ),
                  ),
                  const SizedBox(height: 6),
                  FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: widthFactor + 0.22,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: fill,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: const SizedBox(height: 10),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            DecoratedBox(
              decoration: BoxDecoration(color: fill, shape: BoxShape.circle),
              child: const SizedBox.square(dimension: 20),
            ),
          ],
        ),
      ),
    );

    return ExcludeSemantics(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          row(0.48),
          Divider(
            height: 1,
            indent: FluttyTheme.spacingMd,
            endIndent: FluttyTheme.spacingMd,
            color: colorScheme.outlineVariant,
          ),
          row(0.58),
        ],
      ),
    );
  }
}

class _SelectedKeyStrip extends StatelessWidget {
  const _SelectedKeyStrip({required this.sshKey});

  final SshKey sshKey;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final meta = _KeyInstallSheetState._formatKeyMetadata(sshKey);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            Icon(
              sshKeyIcon(sshKey.keyType),
              size: 18,
              color: colorScheme.onSurfaceVariant,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    sshKey.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: FluttyTheme.itemTitle(
                      theme,
                      background: colorScheme.surfaceContainerLow,
                      selected: true,
                    ),
                  ),
                  Text(
                    meta,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: FluttyTheme.monoStyle.copyWith(
                      fontSize: 11.5,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

enum _BannerTone { warning, error }

class _StatusBanner extends StatelessWidget {
  const _StatusBanner({
    required this.icon,
    required this.tone,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final _BannerTone tone;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final (background, foreground) = switch (tone) {
      _BannerTone.warning => (
        colorScheme.tertiaryContainer,
        colorScheme.onTertiaryContainer,
      ),
      _BannerTone.error => (
        colorScheme.errorContainer,
        colorScheme.onErrorContainer,
      ),
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(icon, size: 18, color: foreground),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                message,
                style: theme.textTheme.bodySmall?.copyWith(color: foreground),
              ),
            ),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(width: FluttyTheme.spacingSm),
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: foreground,
                  minimumSize: const Size(48, 36),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                onPressed: onAction,
                child: Text(actionLabel!),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _StageListCard extends StatelessWidget {
  const _StageListCard({required this.stages, required this.reducedMotion});

  final Map<KeyInstallStage, _StageState> stages;
  final bool reducedMotion;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final entries = stages.entries.toList(growable: false);
    return _GroupedSurface(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var index = 0; index < entries.length; index++) ...[
            _StageRow(
              stage: entries[index].key,
              state: entries[index].value,
              reducedMotion: reducedMotion,
            ),
            if (index < entries.length - 1)
              Divider(
                height: 1,
                indent: FluttyTheme.spacingMd,
                endIndent: FluttyTheme.spacingMd,
                color: colorScheme.outlineVariant,
              ),
          ],
        ],
      ),
    );
  }
}

class _StageRow extends StatelessWidget {
  const _StageRow({
    required this.stage,
    required this.state,
    required this.reducedMotion,
  });

  final KeyInstallStage stage;
  final _StageState state;
  final bool reducedMotion;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final status = switch (state) {
      _StageState.pending => 'waiting',
      _StageState.active => 'working',
      _StageState.done => 'done',
      _StageState.failed => 'failed',
    };
    final label = switch (stage) {
      KeyInstallStage.generate => 'Generate a new key',
      KeyInstallStage.connect => 'Connect with the saved login',
      KeyInstallStage.install => 'Add the key to authorized_keys',
      KeyInstallStage.verify => 'Reconnect with only the key',
      KeyInstallStage.replace => 'Remove the previous key',
    };

    final leading = switch (state) {
      _StageState.pending => Icon(
        Icons.radio_button_unchecked,
        size: 20,
        color: colorScheme.outline,
      ),
      _StageState.active =>
        reducedMotion
            ? Icon(Icons.more_horiz, size: 20, color: colorScheme.onSurface)
            : RepaintBoundary(
                child: SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: colorScheme.primary,
                  ),
                ),
              ),
      _StageState.done => Icon(
        Icons.check_circle_rounded,
        size: 20,
        color: colorScheme.onPrimaryContainer,
      ),
      _StageState.failed => Icon(
        Icons.error_outline_rounded,
        size: 20,
        color: colorScheme.error,
      ),
    };

    final statusColor = switch (state) {
      _StageState.pending => colorScheme.onSurfaceVariant,
      _StageState.active => colorScheme.onSurface,
      _StageState.done => colorScheme.onPrimaryContainer,
      _StageState.failed => colorScheme.error,
    };

    return Semantics(
      label: '$label, $status',
      excludeSemantics: true,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: [
              SizedBox(width: 22, child: Center(child: leading)),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  label,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: state == _StageState.pending
                        ? colorScheme.onSurfaceVariant
                        : colorScheme.onSurface,
                    fontWeight: state == _StageState.active
                        ? FontWeight.w500
                        : null,
                  ),
                ),
              ),
              const SizedBox(width: FluttyTheme.spacingSm),
              Text(
                status,
                style: FluttyTheme.monoStyle.copyWith(
                  fontSize: 12,
                  color: statusColor,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
