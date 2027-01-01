// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart' show SSHChannelRequestError;
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/data/repositories/known_hosts_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/services/authorized_key_install_service.dart';
import 'package:monkeyssh/domain/services/host_key_prompt_handler_provider.dart';
import 'package:monkeyssh/domain/services/interactive_auth_prompt.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/windows_authorized_keys.dart';
import 'package:monkeyssh/domain/services/windows_remote_powershell.dart';

import '../../helpers/mocks.dart';
import '../../helpers/powershell_test_helpers.dart';
import '../../helpers/recording_diagnostics_logger.dart';

const _ed25519 =
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICyzmuYFVXnOvGclmhCuS6X1QWypbVXqzlWgC5mOZJyp';
const _otherEd25519 =
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJMcXnb+sWojKNyzFyh3SeoBK6kRU2FZdvOxMHyn9SFK';

SshKey _key({
  String publicKey = _ed25519,
  String name = 'Phone key',
  String? passphrase,
}) => SshKey(
  id: 7,
  name: name,
  keyType: 'ssh-ed25519',
  publicKey: publicKey,
  privateKey: 'PRIVATE-KEY-MATERIAL',
  passphrase: passphrase,
  createdAt: DateTime(2026),
);

class _ShellResult {
  _ShellResult(this.output, this.home);

  final String output;
  final Directory home;

  File get authorizedKeys => File('${home.path}/.ssh/authorized_keys');

  int mode(String path) => FileStat.statSync(path).mode & 0x1ff;
}

/// Runs the install the way sshd does: [shell] stands in for the account's
/// login shell and parses only the fixed command line, and the script arrives
/// on stdin.
Future<({String stdout, String stderr})> _runAsLoginShell(
  String shell,
  String keyLine, {
  required Directory home,
  bool setHome = true,
  String? script,
}) async {
  final process = await Process.start(
    shell,
    ['-c', authorizedKeyInstallCommand],
    environment: {
      'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
      if (setHome) 'HOME': home.path,
    },
    includeParentEnvironment: false,
  );
  final stdout = process.stdout.transform(utf8.decoder).join();
  final stderr = process.stderr.transform(utf8.decoder).join();
  process.stdin.add(
    utf8.encode(script ?? buildAuthorizedKeyInstallScript(keyLine)),
  );
  await process.stdin.close();
  await process.exitCode;
  return (stdout: await stdout, stderr: await stderr);
}

Future<_ShellResult> _runInstall(
  String shell,
  String keyLine, {
  required Directory home,
  bool setHome = true,
}) async {
  final result = await _runAsLoginShell(
    shell,
    keyLine,
    home: home,
    setHome: setHome,
  );
  expect(result.stderr, isEmpty, reason: 'stderr from $shell');
  return _ShellResult(result.stdout, home);
}

Host _savedHost({String username = 'secret-user'}) => Host(
  id: 3,
  label: 'target',
  hostname: 'secret-host.example.com',
  port: 2222,
  username: username,
  isFavorite: false,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  autoConnectRequiresConfirmation: false,
  autoForwardPorts: false,
  sortOrder: 0,
  notifyAgentAttention: true,
  notifyAgentFinished: true,
  notifyWindowAlerts: true,
  notifyShellNotifications: true,
  pushWhenClosed: true,
  agentHandoff: false,
  agentOrchestrator: false,
  connectOnLaunch: false,
  requirePostQuantum: false,
);

/// Registers tests from authorized_key_install_service_test.dart.
void registerDomainServicesAuthorizedKeyInstallServiceTests() {
  group('authorized_key_install_service', () {
    group('buildAuthorizedKeyLine', () {
      test('adds a sanitized comment to a valid key', () {
        expect(
          buildAuthorizedKeyLine(_ed25519, comment: 'Phone key'),
          '$_ed25519 Phone-key',
        );
        expect(buildAuthorizedKeyLine('$_ed25519\n'), '$_ed25519 monkeyssh');
      });

      test('strips shell syntax and newlines from the comment', () {
        final line = buildAuthorizedKeyLine(
          _ed25519,
          comment: "x'; rm -rf ~ #\nssh-rsa AAAA evil",
        );
        expect(line, startsWith('$_ed25519 '));
        expect(line, isNot(contains("'")));
        expect(line, isNot(contains('\n')));
        expect(line, isNot(contains(';')));
        expect(line.split(' '), hasLength(3));
      });

      test('caps long comments', () {
        final line = buildAuthorizedKeyLine(_ed25519, comment: 'k' * 200);
        expect(line.split(' ').last.length, 64);
      });

      test('rejects unknown types, bad base64, and mismatched blobs', () {
        for (final value in [
          '',
          'ssh-ed25519',
          'ssh-foo AAAAC3NzaC1lZDI1NTE5AAAAICyz',
          'ssh-ed25519 not*base64',
          // An ed25519 blob labelled as RSA.
          'ssh-rsa AAAAC3NzaC1lZDI1NTE5AAAAICyzmuYFVXnOvGclmhCuS6X1QWypbVXqzlWgC5mOZJyp',
        ]) {
          expect(
            () => buildAuthorizedKeyLine(value),
            throwsFormatException,
            reason: value,
          );
        }
      });
    });

    group('install command', () {
      test('the login shell only ever sees a fixed command line', () {
        expect(authorizedKeyInstallCommand, 'exec /bin/sh -s');
        final keyLine = buildAuthorizedKeyLine(
          _ed25519,
          comment: "x'; \$(rm -rf ~) `id` \"q\" \\ #\nssh-rsa AAAA evil",
        );
        final script = buildAuthorizedKeyInstallScript(keyLine);
        // The key travels in the stdin script, quoted for /bin/sh.
        expect(script, startsWith("key='$keyLine'\n"));
        expect(script, contains(authorizedKeyInstallScriptBody));
      });

      test('parses the marker after login noise', () {
        expect(
          parseAuthorizedKeyInstallOutput(
            'Welcome!\n$authorizedKeyInstallMarker=added\n',
          ),
          AuthorizedKeyInstallOutcome.added,
        );
        expect(
          parseAuthorizedKeyInstallOutput(
            '$authorizedKeyInstallMarker=present',
          ),
          AuthorizedKeyInstallOutcome.alreadyPresent,
        );
        expect(
          parseAuthorizedKeyInstallOutput(
            '$authorizedKeyInstallMarker=write_failed\r\n',
          ),
          AuthorizedKeyInstallOutcome.fileNotWritable,
        );
        expect(
          parseAuthorizedKeyInstallOutput('This account is restricted.'),
          AuthorizedKeyInstallOutcome.unexpectedOutput,
        );
        expect(
          parseAuthorizedKeyInstallOutput(
            'echo $authorizedKeyInstallMarker=added in text',
          ),
          AuthorizedKeyInstallOutcome.unexpectedOutput,
        );
      });
    });

    final shells = [
      '/bin/sh',
      '/bin/bash',
      '/bin/zsh',
      '/bin/dash',
      '/bin/ksh',
      '/bin/tcsh',
      '/bin/csh',
      '/usr/bin/fish',
      '/opt/homebrew/bin/fish',
    ].where((path) => !Platform.isWindows && File(path).existsSync());

    group('install script in a real shell', () {
      late Directory home;
      final keyLine = buildAuthorizedKeyLine(_ed25519, comment: 'phone');

      setUp(() {
        home = Directory.systemTemp.createTempSync('monkeyssh-key-install-');
      });

      tearDown(() {
        if (home.existsSync()) home.deleteSync(recursive: true);
      });

      for (final shell in shells) {
        test('$shell creates ~/.ssh with private modes', () async {
          final result = await _runInstall(shell, keyLine, home: home);
          expect(
            parseAuthorizedKeyInstallOutput(result.output),
            AuthorizedKeyInstallOutcome.added,
          );
          expect(result.authorizedKeys.readAsStringSync(), '$keyLine\n');
          expect(result.mode('${home.path}/.ssh'), 0x1c0); // 0700
          expect(result.mode(result.authorizedKeys.path), 0x180); // 0600
        });
      }

      group('verified replacement', () {
        late File file;
        setUp(() {
          final ssh = Directory('${home.path}/.ssh')..createSync();
          file = File('${ssh.path}/authorized_keys');
        });

        Future<AuthorizedKeyInstallOutcome> replace({
          required bool verified,
        }) async {
          final result = await _runAsLoginShell(
            shells.first,
            keyLine,
            home: home,
            script: buildAuthorizedKeyReplacementScript(
              _otherEd25519,
              keyLine,
              verified: verified,
            ),
          );
          expect(result.stderr, isEmpty);
          expect(
            file.parent.listSync().map((e) => e.path),
            unorderedEquals([
              file.path,
              '${file.parent.path}/.monkeyssh-authorized-keys.lock',
            ]),
          );
          return parseAuthorizedKeyInstallOutput(result.stdout);
        }

        test('the writer lock uses a writable file descriptor', () async {
          file.writeAsStringSync('$_otherEd25519 old\n');
          // Simulate a filesystem refusing exclusive locks on read-only fds.
          final script =
              '''
flock() { printf probe >&9; }
${buildAuthorizedKeyInstallScript(keyLine)}
''';
          final result = await _runAsLoginShell(
            shells.first,
            keyLine,
            home: home,
            script: script,
          );
          expect(
            parseAuthorizedKeyInstallOutput(result.stdout),
            AuthorizedKeyInstallOutcome.added,
          );
          final lock = File(
            '${file.parent.path}/.monkeyssh-authorized-keys.lock',
          );
          expect(lock.readAsStringSync(), 'probe');
          expect(lock.statSync().mode & 0x1ff, 0x180);
        });

        test('an append cannot slip between comparison and rename', () async {
          file.writeAsStringSync('$_otherEd25519 old\n');
          const unrelated = 'ssh-rsa OTHER unrelated';
          // Invoke the regular install at the exact point where a successful
          // append would be lost if the replacement did not hold the lock.
          final script =
              '''
mv() {
  /bin/sh -s > "\$HOME/append" <<'APPEND'
${buildAuthorizedKeyInstallScript(unrelated)}
APPEND
  command mv "\$@"
}
${buildAuthorizedKeyReplacementScript(_otherEd25519, keyLine, verified: false)}
''';
          final result = await _runAsLoginShell(
            shells.first,
            keyLine,
            home: home,
            script: script,
          );
          expect(
            parseAuthorizedKeyInstallOutput(result.stdout),
            AuthorizedKeyInstallOutcome.added,
          );
          final append = File('${home.path}/append').readAsStringSync();
          expect(
            parseAuthorizedKeyInstallOutput(append),
            AuthorizedKeyInstallOutcome.busy,
          );
          final retry = await _runInstall(shells.first, unrelated, home: home);
          expect(
            parseAuthorizedKeyInstallOutput(retry.output),
            AuthorizedKeyInstallOutcome.added,
          );
          expect(
            await replace(verified: true),
            AuthorizedKeyInstallOutcome.replaced,
          );
          expect(file.readAsLinesSync(), [keyLine, unrelated]);
        });

        test('keeps old access until verified, then replaces in place', () async {
          const head = ' # $_otherEd25519 backup\r\n\n';
          final old = '  ${_otherEd25519.replaceFirst(' ', '\t')} laptop\r\n';
          const tail =
              'ssh-rsa OTHER $_otherEd25519\nrestrict ssh-rsa OTHER unrelated\n# no final newline';
          file.writeAsStringSync('$head$old$tail');
          expect(
            await replace(verified: false),
            AuthorizedKeyInstallOutcome.added,
          );
          expect(file.readAsStringSync(), '$head$keyLine\r\n$old$tail');
          expect(
            await replace(verified: false),
            AuthorizedKeyInstallOutcome.alreadyPresent,
          );
          expect(
            await replace(verified: true),
            AuthorizedKeyInstallOutcome.replaced,
          );
          expect(file.readAsStringSync(), '$head$keyLine\r\n$tail');
          expect(file.statSync().mode & 0x1ff, 0x180);
        });

        test(
          'keeps an existing new entry and removes duplicate plain old keys',
          () async {
            const kept = '$_ed25519 existing comment\n';
            file.writeAsStringSync('$_otherEd25519 old\n$kept$_otherEd25519');
            expect(
              await replace(verified: false),
              AuthorizedKeyInstallOutcome.alreadyPresent,
            );
            expect(
              await replace(verified: true),
              AuthorizedKeyInstallOutcome.replaced,
            );
            expect(file.readAsStringSync(), kept);
          },
        );

        test('does not remove old access if the new key disappeared', () async {
          const original = '$_otherEd25519 old\n';
          file.writeAsStringSync(original);
          expect(
            await replace(verified: true),
            AuthorizedKeyInstallOutcome.cannotReplace,
          );
          expect(file.readAsStringSync(), original);
        });

        test(
          'refuses missing, commented, restricted and lookalike entries',
          () async {
            for (final original in [
              '# $_otherEd25519\n',
              'restrict $_otherEd25519\n',
              'command="echo test" $_otherEd25519\n',
              'ssh-rsa OTHER $_otherEd25519\n',
              '${_otherEd25519}extra\n',
            ]) {
              file.writeAsStringSync(original);
              expect(
                await replace(verified: false),
                AuthorizedKeyInstallOutcome.cannotReplace,
              );
              expect(file.readAsStringSync(), original);
            }
            const restricted = '$_otherEd25519\nfrom="localhost" $_ed25519\n';
            file.writeAsStringSync(restricted);
            expect(
              await replace(verified: false),
              AuthorizedKeyInstallOutcome.restrictedCopy,
            );
            expect(file.readAsStringSync(), restricted);
          },
        );

        test('SIGKILL releases the lock while an active writer excludes manual installs', () async {
          file.writeAsStringSync('$_otherEd25519 old\n');
          const unrelated = 'ssh-rsa OTHER unrelated';
          // Stop the append after its write, before the shell can run any
          // exit trap. A manual install must fail here and succeed afterwards.
          final manual = buildManualAuthorizedKeyCommand(unrelated);
          final script =
              '''
chmod() {
  /bin/sh -s <<'MANUAL'
$manual
MANUAL
  echo "manual-status=\$?"
  kill -KILL "\$\$"
}
${buildAuthorizedKeyInstallScript(keyLine)}
''';
          final result = await _runAsLoginShell(
            shells.first,
            keyLine,
            home: home,
            script: script,
          );
          expect(result.stdout, contains(RegExp('manual-status=[1-9]')));
          expect(file.readAsLinesSync(), ['$_otherEd25519 old', keyLine]);
          final retry = await Process.run(
            shells.first,
            ['-c', manual],
            environment: {'PATH': '/usr/bin:/bin', 'HOME': home.path},
            includeParentEnvironment: false,
          );
          expect(retry.exitCode, 0);
          expect(
            await replace(verified: true),
            AuthorizedKeyInstallOutcome.replaced,
          );
          expect(file.readAsLinesSync().where((line) => line.isNotEmpty), [
            keyLine,
            unrelated,
          ]);
        });

        test('missing lock tools never permit an unlocked write', () async {
          file.writeAsStringSync('$_otherEd25519 old\n');
          for (final script in [
            buildAuthorizedKeyInstallScript(keyLine),
            buildAuthorizedKeyReplacementScript(
              _otherEd25519,
              keyLine,
              verified: false,
            ),
          ]) {
            final result = await _runAsLoginShell(
              shells.first,
              keyLine,
              home: home,
              script: 'PATH=/nonexistent\n$script',
            );
            expect(
              parseAuthorizedKeyInstallOutput(result.stdout),
              AuthorizedKeyInstallOutcome.lockUnavailable,
            );
            expect(file.readAsStringSync(), '$_otherEd25519 old\n');
          }
        });

        test('refuses to replace a symlink', () async {
          final target = File('${home.path}/target')
            ..writeAsStringSync(_otherEd25519);
          Link(file.path).createSync(target.path);
          expect(
            await replace(verified: false),
            AuthorizedKeyInstallOutcome.cannotReplace,
          );
          expect(target.readAsStringSync(), _otherEd25519);
          expect(Link(file.path).existsSync(), isTrue);
        });

        test('never replaces a key with itself under a different label', () {
          expect(
            () => buildAuthorizedKeyReplacementScript(
              '$_ed25519 saved',
              keyLine,
              verified: true,
            ),
            throwsFormatException,
          );
        });
      });

      test('does not duplicate a key, even with another comment', () async {
        final shell = shells.first;
        await _runInstall(shell, keyLine, home: home);
        final again = await _runInstall(
          shell,
          buildAuthorizedKeyLine(_ed25519, comment: 'renamed'),
          home: home,
        );
        expect(
          parseAuthorizedKeyInstallOutput(again.output),
          AuthorizedKeyInstallOutcome.alreadyPresent,
        );
        expect(again.authorizedKeys.readAsStringSync(), '$keyLine\n');
      });

      test(
        'appends without clobbering and repairs a missing newline',
        () async {
          final shell = shells.first;
          final ssh = Directory('${home.path}/.ssh')..createSync();
          final file = File('${ssh.path}/authorized_keys')
            ..writeAsStringSync('from="10.0.0.1" $_otherEd25519 laptop');
          final result = await _runInstall(shell, keyLine, home: home);
          expect(
            parseAuthorizedKeyInstallOutput(result.output),
            AuthorizedKeyInstallOutcome.added,
          );
          expect(
            file.readAsStringSync(),
            'from="10.0.0.1" $_otherEd25519 laptop\n$keyLine\n',
          );
        },
      );

      for (final options in [
        'command="/usr/bin/rrsync -ro /backup",restrict',
        'from="10.0.0.0/8"',
        'cert-authority',
      ]) {
        test('a copy behind "$options" is reported, not reused', () async {
          final shell = shells.first;
          final ssh = Directory('${home.path}/.ssh')..createSync();
          final original = '$options $keyLine\n';
          final file = File('${ssh.path}/authorized_keys')
            ..writeAsStringSync(original);
          final result = await _runInstall(shell, keyLine, home: home);
          expect(
            parseAuthorizedKeyInstallOutput(result.output),
            AuthorizedKeyInstallOutcome.restrictedCopy,
          );
          expect(file.readAsStringSync(), original);
        });
      }

      test(
        'a CRLF restricted line without a comment is still restricted',
        () async {
          final shell = shells.first;
          final ssh = Directory('${home.path}/.ssh')..createSync();
          const original = 'restrict $_ed25519\r\n';
          final file = File('${ssh.path}/authorized_keys')
            ..writeAsStringSync(original);
          final result = await _runInstall(shell, keyLine, home: home);
          expect(
            parseAuthorizedKeyInstallOutput(result.output),
            AuthorizedKeyInstallOutcome.restrictedCopy,
          );
          expect(file.readAsStringSync(), original);
        },
      );

      test('a CRLF plain line without a comment counts as present', () async {
        final shell = shells.first;
        final ssh = Directory('${home.path}/.ssh')..createSync();
        final file = File('${ssh.path}/authorized_keys')
          ..writeAsStringSync('$_ed25519\r\n');
        final result = await _runInstall(shell, keyLine, home: home);
        expect(
          parseAuthorizedKeyInstallOutput(result.output),
          AuthorizedKeyInstallOutcome.alreadyPresent,
        );
        expect(file.readAsStringSync(), '$_ed25519\r\n');
      });

      test(
        'an unrestricted copy with another comment counts as present',
        () async {
          final shell = shells.first;
          final ssh = Directory('${home.path}/.ssh')..createSync();
          File('${ssh.path}/authorized_keys').writeAsStringSync(
            '$_otherEd25519 laptop\n  $_ed25519 old-comment\n',
          );
          final result = await _runInstall(shell, keyLine, home: home);
          expect(
            parseAuthorizedKeyInstallOutput(result.output),
            AuthorizedKeyInstallOutcome.alreadyPresent,
          );
        },
      );

      test('a commented-out copy does not count as installed', () async {
        final shell = shells.first;
        final ssh = Directory('${home.path}/.ssh')..createSync();
        File('${ssh.path}/authorized_keys').writeAsStringSync('  # $keyLine\n');
        final result = await _runInstall(shell, keyLine, home: home);
        expect(
          parseAuthorizedKeyInstallOutput(result.output),
          AuthorizedKeyInstallOutcome.added,
        );
        expect(result.authorizedKeys.readAsLinesSync(), [
          '  # $keyLine',
          keyLine,
        ]);
      });

      test('removes group and world write bits from existing files', () async {
        final shell = shells.first;
        final ssh = Directory('${home.path}/.ssh')..createSync();
        final file = File('${ssh.path}/authorized_keys')
          ..writeAsStringSync('$_otherEd25519\n');
        await Process.run('chmod', ['777', ssh.path]);
        await Process.run('chmod', ['666', file.path]);
        final result = await _runInstall(shell, keyLine, home: home);
        expect(result.mode(ssh.path) & 0x12, 0); // no g+w / o+w
        expect(result.mode(file.path) & 0x12, 0);
      });

      test('reports a missing home directory', () async {
        final shell = shells.first;
        home.deleteSync(recursive: true);
        final result = await _runInstall(shell, keyLine, home: home);
        expect(
          parseAuthorizedKeyInstallOutput(result.output),
          AuthorizedKeyInstallOutcome.noHomeDirectory,
        );
      });

      for (final shell in shells) {
        Future<void> runManual(String command) async {
          final result = await Process.run(
            shell,
            ['-c', command],
            environment: {'PATH': '/usr/bin:/bin', 'HOME': home.path},
            includeParentEnvironment: false,
          );
          expect(result.exitCode, 0, reason: '${result.stderr}');
        }

        test('$shell runs the manual one-liner idempotently', () async {
          final ssh = Directory('${home.path}/.ssh')..createSync();
          final file = File('${ssh.path}/authorized_keys')
            ..writeAsStringSync('$_otherEd25519 laptop\n');
          final command = buildManualAuthorizedKeyCommand(keyLine);
          await runManual(command);
          await runManual(command);
          expect(file.readAsLinesSync().where((line) => line.isNotEmpty), [
            '$_otherEd25519 laptop',
            keyLine,
          ]);
          expect(FileStat.statSync(file.path).mode & 0x1ff, 0x180);
        });

        test('$shell manual one-liner starts a new line', () async {
          final ssh = Directory('${home.path}/.ssh')..createSync();
          final file = File('${ssh.path}/authorized_keys')
            ..writeAsStringSync('$_otherEd25519 laptop');
          final command = buildManualAuthorizedKeyCommand(keyLine);
          await runManual(command);
          await runManual(command);
          expect(file.readAsLinesSync().where((line) => line.isNotEmpty), [
            '$_otherEd25519 laptop',
            keyLine,
          ]);
        });

        test('$shell manual one-liner ignores commented-out copies', () async {
          final ssh = Directory('${home.path}/.ssh')..createSync();
          final file = File('${ssh.path}/authorized_keys')
            ..writeAsStringSync('# $keyLine\n');
          await runManual(buildManualAuthorizedKeyCommand(keyLine));
          expect(file.readAsLinesSync().where((line) => line.isNotEmpty), [
            '# $keyLine',
            keyLine,
          ]);
        });
      }

      test('reports a read-only authorized_keys', () async {
        final uid = (await Process.run('id', ['-u'])).stdout.toString().trim();
        if (uid == '0') {
          markTestSkipped('root can write read-only files');
          return;
        }
        final ssh = Directory('${home.path}/.ssh')..createSync();
        final file = File('${ssh.path}/authorized_keys')
          ..writeAsStringSync('$_otherEd25519\n');
        await Process.run('chmod', ['400', file.path]);
        final result = await _runAsLoginShell(
          shells.first,
          keyLine,
          home: home,
        );
        expect(
          parseAuthorizedKeyInstallOutput(result.stdout),
          AuthorizedKeyInstallOutcome.fileNotWritable,
        );
        await Process.run('chmod', ['600', file.path]);
        expect(file.readAsStringSync(), '$_otherEd25519\n');
      });
    }, skip: shells.isEmpty ? 'No POSIX shell available' : null);

    group('Windows OpenSSH installer', () {
      late Directory root;
      late File personal;
      late File shared;

      setUp(() async {
        root = await Directory.systemTemp.createTemp('authorized keys ');
        addTearDown(() => root.delete(recursive: true));
        personal = File('${root.path}/.ssh/authorized_keys');
        shared = File('${root.path}/ssh/administrators_authorized_keys');
      });

      // Run the real Windows PowerShell 5.1 command with temporary roots and
      // deterministic group membership. Never query or modify the local sshd.
      Future<AuthorizedKeyInstallOutcome> run({
        bool admin = false,
        bool confirmed = false,
        bool powershell = false,
        String key = _ed25519,
        String? configuredFile,
        bool domainAccount = false,
        bool queryFails = false,
        bool useDns = false,
      }) async {
        var script =
            decodeEncodedPowerShell(
              windowsAuthorizedKeyCommand(forAdministrators: confirmed),
            ).replaceFirst(
              RegExp(r'  \$admin = .*'),
              admin ? r'  $admin = $true' : r'  $admin = $false',
            );
        // Stub the registry and native executable. Exercise parsing of
        // the service arguments, token identity and sshd -T response.
        const config = r'C:\SSH settings\sshd_config';
        final serviceArgs = configuredFile == null ? '' : ' -f "$config"';
        final user = domainAccount ? r'example\operator' : 'operator';
        final fixture =
            '''
\$env:SSH_CONNECTION = '127.0.0.1 12345 127.0.0.1 22'
\$env:USERDOMAIN = 'unrelated'
function Get-ItemPropertyValue {
  return '"' + [Environment]::SystemDirectory + '\\OpenSSH\\sshd.exe"$serviceArgs'
}
function Test-Sshd {
  if (\$args.Count -eq 3) { throw 'default configuration unavailable' }
  if (\$args[1] -ne '-f' -or \$args[2] -ne '$config' -or \$args[4] -cnotlike 'user=$user,*') { exit 2 }
  \$global:LASTEXITCODE = ${queryFails ? 1 : 0}
  'usedns ${useDns ? 'yes' : 'no'}'
  'authorizedkeysfile ${configuredFile ?? ''}'
}
''';
        script = script
            .replaceFirst(r'![IO.File]::Exists($sshd)', r'$false')
            .replaceFirst(r'& $sshd -T', 'Test-Sshd -T')
            .replaceFirst(
              r'keyScope $admin $identity.Name',
              domainAccount ? r"keyScope $admin 'EXAMPLE\Operator'" : r"keyScope $admin ([Environment]::MachineName + '\Operator')",
            );
        final path = powerShellSingleQuote(root.path);
        final command = buildCompactWindowsPowerShellCommand(
          '\$env:USERPROFILE = $path\n'
          '\$env:ProgramData = $path\n'
          '$fixture\n'
          '$script',
        );
        final batch = File('${root.path}/install.cmd');
        if (!powershell) {
          await batch.writeAsString('@echo off\r\n$command\r\n');
        }
        final process = powershell
            ? await Process.start('powershell.exe', [
                '-NoProfile',
                '-NonInteractive',
                '-Command',
                command,
              ])
            : await Process.start('cmd.exe', ['/d', '/c', batch.path]);
        final stdout = process.stdout.transform(utf8.decoder).join();
        final stderr = process.stderr.transform(utf8.decoder).join();
        process.stdin.writeln('$key Phone-key');
        await process.stdin.close();
        expect(await process.exitCode, 0, reason: await stderr);
        return parseAuthorizedKeyInstallOutput(await stdout);
      }

      test(
        'creates a personal file and keeps existing entries byte-for-byte',
        () async {
          expect(await run(), AuthorizedKeyInstallOutcome.added);
          expect(personal.readAsStringSync(), '$_ed25519 Phone-key\r\n');
          const original = '# $_ed25519\r\n$_otherEd25519 previous';
          personal.writeAsStringSync(original);
          expect(
            await run(powershell: true),
            AuthorizedKeyInstallOutcome.added,
          );
          expect(
            personal.readAsStringSync(),
            '$original\r\n$_ed25519 Phone-key\r\n',
          );
          personal.writeAsStringSync('$_ed25519 different comment');
          expect(await run(), AuthorizedKeyInstallOutcome.alreadyPresent);
          expect(personal.readAsStringSync(), '$_ed25519 different comment');
          expect(shared.existsSync(), isFalse);
        },
        tags: ['windows-ci'],
      );

      test(
        'does not bypass restrictions or write with changed scope',
        () async {
          const original = 'command="backup now" $_ed25519\r\n';
          personal
            ..createSync(recursive: true)
            ..writeAsStringSync(original);
          expect(await run(), AuthorizedKeyInstallOutcome.restrictedCopy);
          expect(
            await run(confirmed: true),
            AuthorizedKeyInstallOutcome.customFile,
          );
          expect(personal.readAsStringSync(), original);
        },
        tags: ['windows-ci'],
      );

      test(
        'respects the configured file and refuses unfamiliar paths',
        () async {
          expect(
            await run(configuredFile: '.ssh/authorized_keys', useDns: true),
            AuthorizedKeyInstallOutcome.customFile,
          );
          expect(
            await run(admin: true, configuredFile: 'custom/keys'),
            AuthorizedKeyInstallOutcome.customFile,
          );
          expect(shared.existsSync(), isFalse);
          expect(personal.existsSync(), isFalse);
          expect(
            await run(admin: true, configuredFile: '.ssh/authorized_keys'),
            AuthorizedKeyInstallOutcome.added,
          );
          expect(personal.readAsStringSync(), '$_ed25519 Phone-key\r\n');
          expect(shared.existsSync(), isFalse);
        },
        tags: ['windows-ci'],
      );

      test(
        'keeps the domain in Match and fails closed if -f cannot be read',
        () async {
          expect(
            await run(
              domainAccount: true,
              configuredFile:
                  '__PROGRAMDATA__/ssh/administrators_authorized_keys',
            ),
            AuthorizedKeyInstallOutcome.confirmAdministrators,
          );
          expect(
            await run(configuredFile: '.ssh/authorized_keys', queryFails: true),
            AuthorizedKeyInstallOutcome.customFile,
          );
          expect(personal.existsSync(), isFalse);
          expect(shared.existsSync(), isFalse);
        },
        tags: ['windows-ci'],
      );

      test('refuses a shared file writable by an unrelated SID', () async {
        shared
          ..createSync(recursive: true)
          ..writeAsStringSync('$_otherEd25519\n');
        final setup =
            '''
\$path = ${powerShellSingleQuote(shared.path)}
\$acl = [IO.File]::GetAccessControl(\$path)
\$other = [Security.Principal.SecurityIdentifier]::new('S-1-5-21-122333444-455566777-788899000-8765432')
\$acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(\$other, 'Write', 'Allow'))
[IO.File]::SetAccessControl(\$path, \$acl)
''';
        final result = await Process.run('powershell.exe', [
          '-NoProfile',
          '-EncodedCommand',
          encodePowerShellCommand(setup),
        ]);
        expect(result.stderr, isEmpty);
        expect(
          await run(admin: true, confirmed: true),
          AuthorizedKeyInstallOutcome.fileNotWritable,
        );
        expect(shared.readAsStringSync(), '$_otherEd25519\n');
      }, tags: ['windows-ci']);

      test('requires confirmation and protects the shared file', () async {
        expect(
          await run(admin: true),
          AuthorizedKeyInstallOutcome.confirmAdministrators,
        );
        expect(shared.existsSync(), isFalse);
        expect(personal.existsSync(), isFalse);
        // Let the installer secure the new file. An arbitrary temp directory
        // may grant write access to users outside the Administrators group.
        expect(
          await run(admin: true, confirmed: true, key: _otherEd25519),
          AuthorizedKeyInstallOutcome.added,
        );
        expect(
          await run(admin: true, confirmed: true),
          AuthorizedKeyInstallOutcome.added,
        );
        expect(
          shared.readAsStringSync(),
          '$_otherEd25519 Phone-key\r\n$_ed25519 Phone-key\r\n',
        );
        final check =
            '''
\$acl = [IO.File]::GetAccessControl(${powerShellSingleQuote(shared.path)})
\$acl.AreAccessRulesProtected
\$acl.GetAccessRules(\$true, \$true, [Security.Principal.SecurityIdentifier]).IdentityReference.Value
''';
        final result = await Process.run('powershell.exe', [
          '-NoProfile',
          '-EncodedCommand',
          encodePowerShellCommand(check),
        ]);
        expect(result.stderr, isEmpty);
        expect(
          (result.stdout as String).trim().split(RegExp(r'\s+')),
          unorderedEquals(['True', 'S-1-5-18', 'S-1-5-32-544']),
        );
      }, tags: ['windows-ci']);
    }, skip: !Platform.isWindows);

    group('AuthorizedKeyInstallService', () {
      late AppDatabase db;
      late HostRepository hosts;
      late KeyRepository keys;
      late RecordingDiagnosticsLogger diagnostics;
      late MockSshSession session;
      SshConnectionConfig? capturedConfig;
      late SshConnectionResult nextResult;
      late AuthorizedKeyInstallService service;

      setUpAll(() {
        registerFallbackValue(() async => '');
      });

      setUp(() {
        db = AppDatabase.forTesting(NativeDatabase.memory());
        final secrets = SecretEncryptionService.forTesting();
        hosts = HostRepository(db, secrets);
        keys = KeyRepository(db, secrets);
        diagnostics = RecordingDiagnosticsLogger();
        session = MockSshSession();
        capturedConfig = null;
        nextResult = const SshConnectionResult(success: false, error: 'nope');
        when(() => session.hostId).thenReturn(3);
        when(() => session.connectionId).thenReturn(11);
        when(() => session.remoteIsWindows).thenReturn(false);
        when(() => session.config).thenReturn(
          const SshConnectionConfig(
            hostname: 'secret-host.example.com',
            port: 2222,
            username: 'secret-user',
            password: 'hunter2',
            jumpHost: SshConnectionConfig(
              hostname: 'jump.example.com',
              port: 22,
              username: 'jumper',
            ),
          ),
        );
        service = AuthorizedKeyInstallService(
          hostRepository: hosts,
          connectKeyOnly: (config) async {
            capturedConfig = config;
            return nextResult;
          },
          diagnostics: diagnostics,
        );
      });

      tearDown(() => db.close());

      final stdinBytes = <int>[];

      void stubExec(String stdout, {void Function(String)? onCommand}) {
        stdinBytes.clear();
        when(() => session.runQueuedExec<String>(any())).thenAnswer((
          invocation,
        ) {
          final operation =
              invocation.positionalArguments.first as Future<String> Function();
          return operation();
        });
        when(() => session.execute(any())).thenAnswer((invocation) async {
          onCommand?.call(invocation.positionalArguments.first as String);
          final exec = MockSSHSession();
          when(() => exec.stdout).thenAnswer(
            (_) => Stream.value(Uint8List.fromList(utf8.encode(stdout))),
          );
          when(() => exec.stderr).thenAnswer((_) => const Stream.empty());
          when(() => exec.done).thenAnswer((_) async {});
          when(exec.close).thenReturn(null);
          // The service closes stdin itself, which closes this controller.
          // ignore: close_sinks
          final stdin = StreamController<Uint8List>();
          stdin.stream.listen(stdinBytes.addAll);
          when(() => exec.stdin).thenReturn(stdin.sink);
          return exec;
        });
      }

      test('runs the install command and reports the outcome', () async {
        String? command;
        stubExec(
          'motd\n$authorizedKeyInstallMarker=added\n',
          onCommand: (value) => command = value,
        );
        final outcome = await service.installKey(
          session,
          _key(name: r"Phone key'; $(touch /tmp/pwned) `id`"),
        );
        expect(outcome, AuthorizedKeyInstallOutcome.added);
        // Nothing user-controlled reaches the login shell's command line.
        expect(command, authorizedKeyInstallCommand);
        final script = utf8.decode(stdinBytes);
        expect(
          script,
          startsWith("key='$_ed25519 Phone-key-touch-tmp-pwned-id'\n"),
        );
        expect(script, endsWith(authorizedKeyInstallScriptBody));
        final event = diagnostics.events.single;
        expect(event.fields['outcome'], 'added');
        expect(event.searchableText, isNot(contains('AAAA')));
        expect(event.searchableText, isNot(contains('secret')));
      });

      test('replacement uses the actual session key and keeps both keys out of logs', () async {
        when(() => session.authenticatedPublicKey).thenReturn(_otherEd25519);
        stubExec('$authorizedKeyInstallMarker=replaced\n');
        final outcome = await service.replaceConnectionKey(
          session,
          _key(),
          verified: true,
        );
        expect(outcome, AuthorizedKeyInstallOutcome.replaced);
        expect(utf8.decode(stdinBytes), contains("old='$_otherEd25519'"));
        expect(utf8.decode(stdinBytes), contains('verified=1'));
        expect(
          diagnostics.events.single.searchableText,
          isNot(contains('AAAA')),
        );
      });

      test('a password session cannot remove a key', () async {
        expect(
          await service.replaceConnectionKey(session, _key(), verified: true),
          AuthorizedKeyInstallOutcome.cannotReplace,
        );
        verifyNever(() => session.execute(any()));
      });

      test(
        'Windows sends only the public key over stdin to PowerShell',
        () async {
          when(() => session.remoteIsWindows).thenReturn(true);
          String? command;
          stubExec(
            'banner\r\n$authorizedKeyInstallMarker=added\r\n',
            onCommand: (value) => command = value,
          );
          final outcome = await service.installKey(session, _key());
          expect(outcome, AuthorizedKeyInstallOutcome.added);
          expect(command, startsWith('powershell -NoProfile -NonInteractive'));
          expect(decodeEncodedPowerShell(command!), isNot(contains(_ed25519)));
          expect(command!.length, lessThan(windowsCommandMaxLength));
          expect(utf8.decode(stdinBytes).trim(), '$_ed25519 Phone-key');
          expect(
            diagnostics.events.single.searchableText,
            isNot(contains('AAAA')),
          );
        },
      );

      MockSshClient connectedClient({required String output}) {
        final client = MockSshClient();
        when(() => client.authenticatedPublicKey)
            .thenReturn(base64Decode(_ed25519.split(' ')[1]));
        when(client.close).thenAnswer((_) async {});
        when(
          () => client.run(
            any(),
            runInPty: any(named: 'runInPty'),
            stderr: any(named: 'stderr'),
          ),
        ).thenAnswer((_) async => Uint8List.fromList(utf8.encode(output)));
        return client;
      }

      test('Windows cannot remove the connection key', () async {
        when(() => session.remoteIsWindows).thenReturn(true);
        when(() => session.authenticatedPublicKey).thenReturn(_otherEd25519);
        expect(
          await service.replaceConnectionKey(session, _key(), verified: false),
          AuthorizedKeyInstallOutcome.cannotReplace,
        );
        verifyNever(() => session.execute(any()));
      });

      test('Windows recognizes ConPTY decoration but not a title alone', () async {
        when(() => session.remoteIsWindows).thenReturn(true);
        for (final (text, success) in [
          (
            '\x1b[?25l\x1b[2J\x1b]0;cmd.exe\x07\x1b[H$keyLoginVerifiedMarker\r\n\x1b[?25h',
            true,
          ),
          ('\x1b]0;$keyLoginVerifiedMarker\x07backup only\r\n', false),
        ]) {
          nextResult = SshConnectionResult(
            success: true,
            client: connectedClient(output: text),
          );
          final result = await service.verifyKeyOnlyLogin(
            session,
            _key(),
            savedHost: _savedHost(),
          );
          expect(result.success, success);
        }
      });

      test('a key that refuses a pty fails verification', () async {
        final client = MockSshClient();
        when(() => client.authenticatedPublicKey)
            .thenReturn(base64Decode(_ed25519.split(' ')[1]));
        when(client.close).thenAnswer((_) async {});
        when(
          () => client.run(
            any(),
            runInPty: any(named: 'runInPty'),
            stderr: any(named: 'stderr'),
          ),
        ).thenAnswer((invocation) async {
          // A `restrict` or `no-pty` key still runs plain exec commands.
          if (invocation.namedArguments[#runInPty] == true) {
            // dartssh2 reports a refused pty-req with this (non-Exception).
            // ignore: only_throw_errors
            throw SSHChannelRequestError('Failed to request a pty');
          }
          return Uint8List.fromList(utf8.encode('$keyLoginVerifiedMarker\n'));
        });
        nextResult = SshConnectionResult(success: true, client: client);
        final verification = await service.verifyKeyOnlyLogin(
          session,
          _key(),
          savedHost: _savedHost(),
        );
        expect(verification.success, isFalse);
        expect(verification.error, contains('normal shell'));
        verify(client.close).called(1);
      });

      test(
        'verifies the saved host with only the key and no password',
        () async {
          final client = connectedClient(output: '$keyLoginVerifiedMarker\n');
          nextResult = SshConnectionResult(success: true, client: client);
          final verification = await service.verifyKeyOnlyLogin(
            session,
            _key(passphrase: 'pp'),
            savedHost: _savedHost(),
          );
          expect(verification.success, isTrue);
          final config = capturedConfig!;
          expect(config.password, isNull);
          expect(config.identityKeys, isNull);
          expect(config.privateKey, 'PRIVATE-KEY-MATERIAL');
          expect(config.passphrase, 'pp');
          expect(config.hostname, 'secret-host.example.com');
          expect(config.port, 2222);
          expect(config.username, 'secret-user');
          expect(config.jumpHost!.hostname, 'jump.example.com');
          // A fixed command; nothing user-controlled reaches the login shell.
          verify(
            () => client.run(
              'echo $keyLoginVerifiedMarker',
              runInPty: true,
              stderr: any(named: 'stderr'),
            ),
          ).called(1);
          verify(client.close).called(1);
          for (final event in diagnostics.events) {
            expect(event.searchableText, isNot(contains('secret')));
            expect(event.searchableText, isNot(contains('PRIVATE')));
          }
        },
      );

      test(
        'a working shell authenticated with another key is not proof',
        () async {
          final client = connectedClient(output: '$keyLoginVerifiedMarker\n');
          when(() => client.authenticatedPublicKey)
              .thenReturn(base64Decode(_otherEd25519.split(' ')[1]));
          nextResult = SshConnectionResult(success: true, client: client);
          final result = await service.verifyKeyOnlyLogin(
            session,
            _key(),
            savedHost: _savedHost(),
          );
          expect(result.success, isFalse);
          verify(client.close).called(1);
        },
      );

      test('reports a rejected key', () async {
        nextResult = const SshConnectionResult(
          success: false,
          error: 'Authentication failed: All authentication methods failed',
        );
        final verification = await service.verifyKeyOnlyLogin(
          session,
          _key(),
          savedHost: _savedHost(),
        );
        expect(verification.success, isFalse);
        expect(verification.error, contains('Authentication failed'));
      });

      test('a forced command or restricted login fails verification', () async {
        final client = connectedClient(output: 'This key only runs backups.\n');
        nextResult = SshConnectionResult(success: true, client: client);
        final verification = await service.verifyKeyOnlyLogin(
          session,
          _key(),
          savedHost: _savedHost(),
        );
        expect(verification.success, isFalse);
        expect(verification.error, contains('normal shell'));
        verify(client.close).called(1);
      });

      test(
        'verifies the account saved now, not the one the session used',
        () async {
          final client = connectedClient(output: '$keyLoginVerifiedMarker\n');
          nextResult = SshConnectionResult(success: true, client: client);
          await service.verifyKeyOnlyLogin(
            session,
            _key(),
            savedHost: _savedHost(username: 'deploy'),
          );
          expect(capturedConfig!.username, 'deploy');
        },
      );

      test(
        'a session only counts when its endpoints match the saved host',
        () async {
          final bastionId = await hosts.insert(
            HostsCompanion.insert(
              label: 'jump',
              hostname: 'JUMP.example.com',
              username: 'jumper',
            ),
          );
          final targetId = await hosts.insert(
            HostsCompanion.insert(
              label: 'target',
              hostname: 'secret-host.example.com',
              port: const Value(2222),
              username: 'secret-user',
              jumpHostId: Value(bastionId),
            ),
          );
          final target = (await hosts.getById(targetId))!;
          expect(
            await service.sessionMatchesSavedHost(session, target),
            isTrue,
          );
          expect(
            await service.sessionMatchesSavedHost(
              session,
              target.copyWith(username: 'deploy'),
            ),
            isFalse,
          );
          expect(
            await service.sessionMatchesSavedHost(
              session,
              target.copyWith(jumpHostId: const Value(null)),
            ),
            isFalse,
          );
        },
      );

      test('reuses only a session that matches the saved host', () async {
        final targetId = await hosts.insert(
          HostsCompanion.insert(
            label: 'target',
            hostname: 'secret-host.example.com',
            port: const Value(2222),
            username: 'deploy',
          ),
        );
        final target = (await hosts.getById(targetId))!;
        // The open session is logged in as secret-user via a jump host.
        expect(await service.reusableSessionFor(target, [session]), isNull);
      });

      test('the verifier never falls back to a password prompt', () async {
        final container = ProviderContainer(
          overrides: [
            knownHostsRepositoryProvider.overrideWithValue(
              KnownHostsRepository(db),
            ),
            hostKeyPromptHandlerProvider.overrideWithValue(null),
            interactiveAuthPromptHandlerProvider.overrideWithValue(
              (_) async => ['hunter2'],
            ),
          ],
        );
        addTearDown(container.dispose);
        final verifier = container.read(keyOnlyVerifierSshServiceProvider);
        expect(verifier.interactiveAuthPromptHandler, isNull);
        expect(verifier.hostRepository, isNull);
        expect(verifier.keyRepository, isNull);
      });

      test(
        'only the credentials verified before sync can replace a key',
        () async {
          final hostId = await hosts.insert(
            HostsCompanion.insert(
              label: 'test',
              hostname: 'host',
              username: 'user',
            ),
          );
          final original = (await hosts.getById(hostId))!;
          when(() => session.config)
              .thenReturn(SshConnectionConfig.fromHost(original));
          final key = _key(passphrase: 'original');
          await keys.insert(key.toCompanion(false));
          for (final changed in [
            key.copyWith(privateKey: 'changed'),
            key.copyWith(passphrase: const Value('changed')),
            key.copyWith(passphrase: const Value(null)),
          ]) {
            await keys.update(changed);
            expect(
              await service.switchHostToKey(session, original, key),
              isFalse,
            );
            expect((await hosts.getById(hostId))!.keyId, isNull);
          }
          // An unreadable passphrase must not be treated as a missing one.
          await (db.update(db.sshKeys)..where((k) => k.id.equals(key.id)))
              .write(const SshKeysCompanion(passphrase: Value('ENCv1:broken')));
          expect(
            await service.switchHostToKey(session, original, _key()),
            isFalse,
          );
          expect((await hosts.getById(hostId))!.keyId, isNull);
          await keys.update(key);
          expect(await service.switchHostToKey(session, original, key), isTrue);
          expect((await hosts.getById(hostId))!.keyId, key.id);
        },
      );

      test(
        'an intervening key selection wins over a verified replacement',
        () async {
          final hostId = await hosts.insert(
            HostsCompanion.insert(
              label: 'test',
              hostname: 'host',
              username: 'user',
            ),
          );
          final original = (await hosts.getById(hostId))!;
          when(() => session.config)
              .thenReturn(SshConnectionConfig.fromHost(original));
          Future<int> insertKey(String name, String publicKey) => keys.insert(
            SshKeysCompanion.insert(
              name: name,
              keyType: 'ssh-ed25519',
              publicKey: publicKey,
              privateKey: _key().privateKey,
            ),
          );
          final chosen = await insertKey('chosen', _otherEd25519);
          final verified = await insertKey('verified', _ed25519);
          await hosts.updateFields(
            hostId,
            HostsCompanion(keyId: Value(chosen)),
          );
          expect(
            await service.switchHostToKey(
              session,
              original,
              _key().copyWith(id: verified),
            ),
            isFalse,
          );
          expect((await hosts.getById(hostId))!.keyId, chosen);
          expect(diagnostics.events, isEmpty);
        },
      );

      test('a deleted host cannot count as a successful switch', () async {
        final original = _savedHost();
        when(() => session.config)
            .thenReturn(SshConnectionConfig.fromHost(original));
        await keys.insert(_key().toCompanion(false));
        expect(
          await service.switchHostToKey(session, original, _key()),
          isFalse,
        );
        expect(diagnostics.events, isEmpty);
      });

      test('switches the host to the key and removes the password', () async {
        final key = _key();
        await keys.insert(key.toCompanion(false));
        final hostId = await hosts.insert(
          HostsCompanion.insert(
            label: 'h',
            hostname: 'h',
            username: 'u',
            password: const Value('hunter2'),
          ),
        );

        final original = (await hosts.getById(hostId))!;
        when(() => session.config)
            .thenReturn(SshConnectionConfig.fromHost(original));
        expect(await service.switchHostToKey(session, original, key), isTrue);
        var host = (await hosts.getById(hostId))!;
        expect(host.keyId, key.id);
        expect(host.password, 'hunter2');

        Future<bool> removePassword() => service.switchHostToKey(
          session,
          original,
          key,
          removePassword: true,
        );
        await hosts.update(host.copyWith(requirePostQuantum: true));
        expect(await removePassword(), isFalse);
        expect((await hosts.getById(hostId))!.password, 'hunter2');
        await hosts.update(host.copyWith(password: const Value('new')));
        expect(await removePassword(), isFalse);
        expect((await hosts.getById(hostId))!.password, 'new');
        await hosts.update(host);
        expect(await removePassword(), isTrue);
        host = (await hosts.getById(hostId))!;
        expect(host.keyId, key.id);
        expect(host.password, isNull);
        expect(diagnostics.events.last.fields['passwordRemoved'], isTrue);
      });
    });
  });
}
