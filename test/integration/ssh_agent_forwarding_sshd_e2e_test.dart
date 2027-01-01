import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/data/repositories/known_hosts_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/services/authorized_key_install_service.dart';
import 'package:monkeyssh/domain/services/host_agent_forwarding_service.dart';
import 'package:monkeyssh/domain/services/host_key_verification.dart';
import 'package:monkeyssh/domain/services/key_service.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart'
    show shellEscapePosix;
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_agent_forwarding.dart';
import 'package:monkeyssh/domain/services/ssh_security.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

// Runs the app's agent forwarding against a private OpenSSH sshd that the test
// starts on a free loopback port with throwaway keys. The phone side goes
// through SshService.connectToHost with real repositories and settings, then
// the host's own ssh(1) authenticates back to that sshd through the forwarded
// agent:
//
//   MONKEYSSH_AGENT_FORWARDING_E2E=1 flutter test \
//     test/integration/ssh_agent_forwarding_sshd_e2e_test.dart
//
// Needs sshd, ssh, ssh-add and ssh-keygen (stock on macOS); sshd runs as the
// current user, so no root is involved and the system sshd is not touched.
//
// OpenSSH 10.1 and later create the forwarded agent socket under ~/.ssh/agent
// in the passwd home directory of the user sshd runs as; $HOME does not move
// it. On those versions the test would write into your real ~/.ssh, so it
// also needs MONKEYSSH_AGENT_FORWARDING_E2E_REAL_SSH_DIR=1 there.
const _sshd = '/usr/sbin/sshd';
const _sshKeygen = 'ssh-keygen';
const _hybrid = 'ssh-mldsa44-ed25519';

final _enabled = Platform.environment['MONKEYSSH_AGENT_FORWARDING_E2E'] == '1';
final _allowsRealSshDir =
    Platform.environment['MONKEYSSH_AGENT_FORWARDING_E2E_REAL_SSH_DIR'] == '1';

/// Whether this machine's OpenSSH puts forwarded agent sockets in the real
/// ~/.ssh/agent (10.1 and later). An unknown version counts as yes.
bool _agentSocketsInRealSshDir() {
  try {
    final result = Process.runSync(_sshd, ['-V']);
    final match = RegExp(r'OpenSSH_(\d+)\.(\d+)')
        .firstMatch('${result.stderr}${result.stdout}');
    if (match == null) {
      return true;
    }
    final major = int.parse(match[1]!);
    final minor = int.parse(match[2]!);
    return major > 10 || (major == 10 && minor >= 1);
  } on ProcessException {
    return true;
  }
}

String? _skipReason() {
  if (!_enabled || !File(_sshd).existsSync()) {
    return 'Set MONKEYSSH_AGENT_FORWARDING_E2E=1 on a machine with $_sshd.';
  }
  if (!_allowsRealSshDir && _agentSocketsInRealSshDir()) {
    return 'OpenSSH 10.1 and later put the forwarded agent socket in your '
        'real ~/.ssh/agent. Also set '
        'MONKEYSSH_AGENT_FORWARDING_E2E_REAL_SSH_DIR=1 to allow that.';
  }
  return null;
}

bool _daemonAllowsHybrid(String config) {
  final lines = const LineSplitter().convert(config);
  bool allows(String option) => lines.any((line) {
    final fields = line.trim().split(RegExp(r'\s+'));
    return fields.length == 2 &&
        fields.first.toLowerCase() == option &&
        fields.last.split(',').contains(_hybrid);
  });

  return allows('hostkeyalgorithms') && allows('pubkeyacceptedalgorithms');
}

Future<bool> _supportsHybrid() async {
  final types = await Process.run('ssh', ['-Q', 'key']);
  if (types.exitCode != 0 ||
      !const LineSplitter().convert(types.stdout as String).contains(_hybrid)) {
    return false;
  }

  // The client on PATH may be newer than the daemon. Our isolated config
  // inherits sshd's algorithm defaults, without the system configuration.
  // Older daemons that lack -G also predate the hybrid algorithm.
  final config = await Process.run(_sshd, ['-G', '-f', '/dev/null']);
  return config.exitCode == 0 && _daemonAllowsHybrid(config.stdout as String);
}

Future<void> _keygen(String path, String type) async {
  final result = await Process.run(_sshKeygen, [
    '-q',
    '-t',
    type,
    if (type == 'rsa') ...['-b', '2048'],
    '-N',
    '',
    '-C',
    '',
    '-f',
    path,
  ]);
  if (result.exitCode != 0) {
    fail('ssh-keygen failed: ${result.stderr}');
  }
}

Future<int> _freePort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

Future<void> _waitForPort(int port) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (DateTime.now().isBefore(deadline)) {
    try {
      final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
      socket.destroy();
      return;
    } on SocketException {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
  fail('sshd did not start listening on $port');
}

void main() {
  test('hybrid forwarding requires both daemon algorithm lists', () {
    const host = 'HostKeyAlgorithms ssh-ed25519,$_hybrid';
    const user = 'PubkeyAcceptedAlgorithms $_hybrid,ssh-ed25519';
    expect(_daemonAllowsHybrid('$host\n$user'), isTrue);
    expect(
      _daemonAllowsHybrid('HostKeyAlgorithms ssh-ed25519\n$user'),
      isFalse,
    );
    expect(
      _daemonAllowsHybrid('$host\nPubkeyAcceptedAlgorithms ssh-ed25519'),
      isFalse,
    );
    expect(_daemonAllowsHybrid('$host-cert\n$user'), isFalse);
    expect(_daemonAllowsHybrid(''), isFalse);
  });

  // Separate from forwarding so this never creates sockets under ~/.ssh.
  test(
    'strict SSH checks the negotiated host, exchange and accepted login key',
    () async {
      expect(await _supportsHybrid(), isTrue, reason: 'Requires OpenSSH 10.6+');
      final dir = await Directory.systemTemp.createTemp('monkeyssh-pq-');
      addTearDown(() => dir.delete(recursive: true));
      String path(String name) => '${dir.path}/$name';
      await _keygen(path('host'), _hybrid);
      await _keygen(path('classical'), 'ed25519');
      await _keygen(path('login'), _hybrid);
      await _keygen(path('other'), 'ed25519');
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final trusted = KnownHostsRepository(db);
      final service = SshService(
        knownHostsRepository: trusted,
        hostKeyPromptHandler: (request) async => HostKeyTrustDecision.trust,
      );
      final hybridKey = await File(path('login')).readAsString();
      final oldKey = await File(path('other')).readAsString();
      Future<int> start(String name, String hostKey, String options) async {
        final port = await _freePort();
        final config = path('$name.conf');
        await File(config).writeAsString('''
Port $port
ListenAddress 127.0.0.1
HostKey ${path(hostKey)}
AuthorizedKeysFile ${path('login.pub')} ${path('other.pub')}
PidFile ${path('$name.pid')}
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
AllowAgentForwarding no
$options
''');
        final daemon = await Process.start(_sshd, ['-D', '-e', '-f', config]);
        addTearDown(() async {
          daemon.kill();
          await daemon.exitCode;
        });
        unawaited(daemon.stdout.drain<void>());
        unawaited(daemon.stderr.drain<void>());
        await _waitForPort(port);
        return port;
      }

      Future<SshConnectionResult> connect(
        int port, {
        bool strict = true,
        String? key,
        List<SshKey>? candidates,
      }) => service.connect(
        SshConnectionConfig(
          hostname: '127.0.0.1',
          port: port,
          username: Platform.environment['USER']!,
          requirePostQuantum: strict,
          privateKey: candidates == null ? key ?? hybridKey : null,
          identityKeys: candidates,
          connectionTimeout: const Duration(seconds: 5),
        ),
      );

      final port = await start('hybrid', 'host', '');
      final ok = await connect(port);
      expect(ok.success, isTrue, reason: ok.error);
      final client = ok.client!;
      addTearDown(client.close);
      final security = sshSecurityOf(client)!;
      expect(security.isPostQuantum, isTrue);
      expect(security.authentication, [_hybrid]);
      expect(security.transport.clientCipher, 'aes256-gcm@openssh.com');
      expect(security.transport.serverCipher, 'aes256-gcm@openssh.com');
      expect(security.transport.clientMac, isNull);
      await client.rekey();
      expect(sshSecurityOf(client)!.isPostQuantum, isTrue);

      final wrongLogin = await connect(port, key: oldKey);
      expect(wrongLogin.success, isFalse);
      expect(wrongLogin.error, contains('login key'));
      final oldPort = await start('legacy', 'classical', '');
      final wrongHost = await connect(oldPort);
      expect(wrongHost.success, isFalse);
      expect(wrongHost.error, contains('server key'));
      expect(await trusted.getByHost('127.0.0.1', oldPort), isNull);
      final legacy = await connect(oldPort, strict: false, key: oldKey);
      expect(legacy.success, isTrue, reason: legacy.error);
      addTearDown(legacy.client!.close);
      final actual = sshSecurityOf(legacy.client!)!;
      expect(actual.isPostQuantum, isFalse);
      expect(actual.authentication, ['ssh-ed25519']);
      expect(actual.transport.hostKey, 'ssh-ed25519');
      expect((await connect(oldPort)).success, isFalse);

      final oldKex = await start(
        'kex',
        'host',
        'KexAlgorithms curve25519-sha256',
      );
      expect((await connect(oldKex)).success, isFalse);
      final oldLogin = await start(
        'user',
        'host',
        'PubkeyAcceptedAlgorithms ssh-ed25519',
      );
      final candidates = [
        for (final (id, type, key) in [
          (1, _hybrid, hybridKey),
          (2, 'ssh-ed25519', oldKey),
        ])
          SshKey(
            id: id,
            name: type,
            keyType: type,
            publicKey: '',
            privateKey: key,
            createdAt: DateTime(2026),
          ),
      ];
      // The second key would work, but only in compatibility mode.
      expect(
        (await connect(oldLogin, candidates: candidates)).success,
        isFalse,
      );
      final fallback = await connect(
        oldLogin,
        strict: false,
        candidates: candidates,
      );
      expect(fallback.success, isTrue, reason: fallback.error);
      addTearDown(fallback.client!.close);
      expect(sshSecurityOf(fallback.client!)!.authentication, ['ssh-ed25519']);

      // Only accepted signatures count, including partial successes.
      final multi = await start(
        'multi',
        'host',
        'AuthenticationMethods publickey,publickey',
      );
      final both = await connect(multi, strict: false, candidates: candidates);
      expect(both.success, isTrue, reason: both.error);
      addTearDown(both.client!.close);
      final factors = sshSecurityOf(both.client!)!;
      expect(factors.authentication, [_hybrid, 'ssh-ed25519']);
      expect(factors.isPostQuantum, isFalse);
    },
    skip: Platform.environment['MONKEYSSH_PQ_E2E'] == '1'
        ? false
        : 'Set MONKEYSSH_PQ_E2E=1 on a machine with OpenSSH 10.6+.',
  );

  test(
    'a host authenticates onward with forwarded phone keys',
    () async {
      final user = Platform.environment['USER']!;
      final dir = await Directory.systemTemp.createTemp('monkeyssh-agent-');
      addTearDown(() => dir.delete(recursive: true));
      String path(String name) => '${dir.path}/$name';

      // On OpenSSH 10.6+ exercise both signature directions and an onward
      // login. Older OpenSSH still runs the original Ed25519/RSA scenario.
      final supportsHybrid = await _supportsHybrid();
      final algorithm = supportsHybrid ? _hybrid : 'ed25519';
      await _keygen(path('host_key'), algorithm);
      await _keygen(path('login'), algorithm);
      await _keygen(path('onward_ed25519'), 'ed25519');
      await _keygen(path('onward_rsa'), 'rsa');
      await _keygen(path('unchosen'), 'ed25519');
      await File(path('authorized_keys')).writeAsString(
        [
          for (final name in ['login', 'onward_ed25519', 'onward_rsa'])
            await File(path('$name.pub')).readAsString(),
        ].join(),
      );

      // The phone stores every key; the host only ever gets the agent, and
      // only for the keys chosen for it.
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryption = SecretEncryptionService.forTesting();
      final keys = KeyRepository(db, encryption);
      final hosts = HostRepository(db, encryption);
      Future<int> storeKey(String name, String file) async => keys.insert(
        SshKeysCompanion.insert(
          name: name,
          keyType: file == 'login' && supportsHybrid ? _hybrid : 'ed25519',
          publicKey: await File(path('$file.pub')).readAsString(),
          privateKey: await File(path(file)).readAsString(),
        ),
      );
      final loginKey = await storeKey('login', 'login');
      final ed25519Key = await storeKey('phone ed25519', 'onward_ed25519');
      final rsaKey = await storeKey('phone rsa', 'onward_rsa');
      final hybridKey = supportsHybrid
          ? await KeyService(keys).generateKey(
              name: 'phone hybrid',
              keyType: SshKeyType.mlDsa44Ed25519,
              passphrase: 'test',
              kdfRounds: 1,
            )
          : null;
      if (supportsHybrid) {
        final line = buildAuthorizedKeyLine(hybridKey!.publicKey);
        await File(path('onward_hybrid.pub')).writeAsString('$line\n');
      }
      await storeKey('unchosen', 'unchosen');
      for (final name in ['onward_ed25519', 'onward_rsa', 'unchosen']) {
        await File(path(name)).delete();
      }

      final port = await _freePort();
      await File(path('sshd_config')).writeAsString('''
Port $port
ListenAddress 127.0.0.1
HostKey ${path('host_key')}
AuthorizedKeysFile ${path('authorized_keys')} ${path('.ssh/authorized_keys')}
PidFile ${path('sshd.pid')}
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
AllowAgentForwarding yes
''');
      final sshd = await Process.start(_sshd, [
        '-D',
        '-e',
        '-f',
        path('sshd_config'),
      ]);
      addTearDown(sshd.kill);
      unawaited(sshd.stdout.drain<void>());
      unawaited(sshd.stderr.drain<void>());
      await _waitForPort(port);

      final hostId = await hosts.insert(
        HostsCompanion.insert(
          label: 'local sshd',
          hostname: '127.0.0.1',
          port: Value(port),
          username: user,
          keyId: Value(loginKey),
        ),
      );
      final forwardingSettings = HostAgentForwardingService(
        SettingsService(db),
      );
      await forwardingSettings.setForHost(
        hostId,
        HostAgentForwardingSettings(
          enabled: true,
          confirmEachSignature: true,
          keyIds: [ed25519Key, rsaKey, ?hybridKey?.id],
        ),
      );
      final requests = <SshAgentSignatureRequest>[];
      var approve = true;
      final keyLoader = ForwardedAgentKeyLoader(keys);
      String? presentedType;
      final service = SshService(
        hostRepository: hosts,
        keyRepository: keys,
        knownHostsRepository: KnownHostsRepository(db),
        hostKeyPromptHandler: (request) async {
          presentedType = request.presentedHostKey.trustedKeyType;
          return HostKeyTrustDecision.trust;
        },
        agentForwardingResolver: (host) => resolveHostAgentForwarding(
          host,
          loadSettings: forwardingSettings.getForHost,
          settingsChanges: forwardingSettings.changes,
          isUnlocked: () async => true,
          loadKeys: keyLoader.load,
          confirm: (request) async {
            requests.add(request);
            return approve
                ? SshAgentSignatureDecision.approved
                : SshAgentSignatureDecision.declined;
          },
        ),
      );
      addTearDown(service.disconnectAll);

      final result = await service.connectToHost(hostId);
      expect(result.success, isTrue, reason: result.error);
      expect(presentedType, supportsHybrid ? _hybrid : 'ssh-ed25519');
      final client = result.client!;
      final forwarding = service
          .getSession(result.connectionId!)!
          .config
          .agentForwarding!;

      Future<String> run(String command) async =>
          utf8.decode(await client.run(command), allowMalformed: true);
      String onward(String key) =>
          'ssh -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=no '
          '-o UserKnownHostsFile=/dev/null -o IdentitiesOnly=yes '
          '-i ${path('$key.pub')} -p $port $user@127.0.0.1 echo onward-ok '
          '2>&1';

      if (hybridKey != null) {
        // Run the app's install script over SSH, with HOME explicitly confined
        // to the temporary directory. Only the public line crosses the wire.
        final script = buildAuthorizedKeyInstallScript(
          buildAuthorizedKeyLine(hybridKey.publicKey, comment: hybridKey.name),
        );
        for (final outcome in [
          AuthorizedKeyInstallOutcome.added,
          AuthorizedKeyInstallOutcome.alreadyPresent,
        ]) {
          final channel = await client.execute(
            'env HOME=${shellEscapePosix(dir.path)} /bin/sh -s',
          );
          final output = channel.stdout
              .cast<List<int>>()
              .transform(utf8.decoder)
              .join();
          unawaited(channel.stderr.drain<void>());
          channel.stdin.add(Uint8List.fromList(utf8.encode(script)));
          await channel.stdin.close();
          expect(parseAuthorizedKeyInstallOutput(await output), outcome);
          await channel.done;
          channel.close();
        }
        expect(
          await File(path('.ssh/authorized_keys')).readAsLines(),
          hasLength(1),
        );
      }

      final listed = await run('ssh-add -l');
      expect(listed, contains('phone ed25519'));
      expect(listed, contains('phone rsa'));
      expect(listed, isNot(contains('unchosen')));
      expect(listed, isNot(contains('login')));

      // Every later session on the connection must still work: sshd refuses
      // the repeated agent request, but SSH_AUTH_SOCK still reaches it.
      expect(await run(onward('onward_ed25519')), contains('onward-ok'));
      expect(await run(onward('onward_rsa')), contains('onward-ok'));
      if (supportsHybrid) {
        expect(listed, contains('phone hybrid'));
        expect(await run(onward('onward_hybrid')), contains('onward-ok'));
      }
      expect(requests.map((request) => request.keyLabel), [
        'phone ed25519',
        'phone rsa',
        if (supportsHybrid) 'phone hybrid',
      ]);
      expect(requests.every((request) => request.username == user), isTrue);
      expect(forwarding.status.value.signatureCount, supportsHybrid ? 3 : 2);

      approve = false;
      final refused = await run(onward('onward_ed25519'));
      expect(refused, isNot(contains('onward-ok')));
      expect(refused, contains('Permission denied'));
      expect(forwarding.status.value.signatureCount, supportsHybrid ? 3 : 2);

      // Turning forwarding off applies to the open connection.
      await forwardingSettings.setForHost(
        hostId,
        const HostAgentForwardingSettings(),
      );
      expect(await run('ssh-add -l 2>&1'), isNot(contains('phone')));
    },
    skip: _skipReason() ?? false,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
