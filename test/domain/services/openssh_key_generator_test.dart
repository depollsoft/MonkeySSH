// ignore_for_file: public_member_api_docs

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/key_service.dart';
import 'package:monkeyssh/domain/services/openssh_key_generator.dart';

import '../../helpers/ssh_key_fixtures.dart';

bool _sshKeygenAvailable() {
  try {
    // We only care that the binary can be launched; any exit code means it is
    // present. A missing binary throws a ProcessException.
    Process.runSync('ssh-keygen', ['-y', '-f', '/nonexistent-monkeyssh-probe']);
    return true;
  } on ProcessException {
    return false;
  }
}

/// Reads the algorithm name (first SSH string) from a public-key blob.
String _algorithm(Uint8List blob) {
  final length = (blob[0] << 24) | (blob[1] << 16) | (blob[2] << 8) | blob[3];
  return String.fromCharCodes(blob.sublist(4, 4 + length));
}

int _bcryptRounds(String pem) {
  final bytes = base64Decode(
    pem.split('\n').where((line) => !line.startsWith('-----')).join(),
  );
  var offset = 'openssh-key-v1\x00'.length;
  Uint8List readString() {
    final length = ByteData.sublistView(bytes).getUint32(offset);
    offset += 4;
    final value = Uint8List.sublistView(bytes, offset, offset + length);
    offset += length;
    return value;
  }

  expect(utf8.decode(readString()), 'aes256-ctr');
  expect(utf8.decode(readString()), 'bcrypt');
  final options = readString();
  return ByteData.sublistView(options).getUint32(options.length - 4);
}

Future<String> _sshKeygenPublicKey(String pem, String passphrase) async {
  final dir = await Directory.systemTemp.createTemp('keygen-test-');
  try {
    final file = File('${dir.path}/id');
    await file.writeAsString(pem);
    if (!Platform.isWindows) {
      await Process.run('chmod', ['600', file.path]);
    }
    final result = await Process.run('ssh-keygen', [
      '-y',
      '-P',
      passphrase,
      '-f',
      file.path,
    ]);
    if (result.exitCode != 0) {
      fail('ssh-keygen rejected the key: ${result.stderr}');
    }
    return (result.stdout as String).trim();
  } finally {
    await dir.delete(recursive: true);
  }
}

bool _hybridKeygenAvailable() {
  try {
    final result = Process.runSync('ssh', ['-Q', 'key']);
    return const LineSplitter()
        .convert(result.stdout as String)
        .contains('ssh-mldsa44-ed25519');
  } on ProcessException {
    return false;
  }
}

void main() {
  final sshKeygen = _sshKeygenAvailable();

  group('parseOpenSshPrivateKeys', () {
    test('parses a batch in one call and isolates unusable keys', () async {
      final parsed = await parseOpenSshPrivateKeys([
        ('invalid PEM', null),
        (sshEd25519EncryptedPrivateKey, 'incorrect'),
        (sshEd25519EncryptedPrivateKey, sshKeyFixturePassphrase),
        (sshEd25519PrivateKey, ''),
      ]);

      expect(parsed.map((keys) => keys.length), [0, 0, 1, 1]);
      expect(await parseOpenSshPrivateKeys(const []), isEmpty);
    });
  });

  group('generateOpenSshKey', () {
    test(
      'hybrid private keys must match both public fields and both seeds',
      () async {
        final generated = await generateOpenSshKey(
          keyType: SshKeyType.mlDsa44Ed25519,
          comment: 'hybrid',
        );
        final key = SSHKeyPair.fromPem(generated.privateKeyPem).single;
        expect(key.type, 'ssh-mldsa44-ed25519');
        expect(key.toPublicKey().encode(), generated.publicKeyBlob);
        expect(key.comment, 'hybrid');
        final outer = OpenSSHKeyPairs.decode(
          SSHPem.decode(generated.privateKeyPem).content,
        );
        final blob = outer.publicKeys.single;
        // Two checkints precede the repeated public blob and the seed string.
        final seed = 8 + blob.length + 4;
        for (final offset in [8 + blob.length - 1, seed, seed + 32]) {
          final damaged = Uint8List.fromList(outer.privateKeyBlob);
          damaged[offset] ^= 1;
          final pem = OpenSSHKeyPairs.unencrypted(
            publicKeys: [blob],
            privateKeyBlob: damaged,
          ).toPem();
          expect(
            () => SSHKeyPair.fromPem(pem),
            throwsA(isA<SSHKeyDecodeError>()),
          );
        }
        blob[blob.length - 1] ^= 1;
        expect(
          () => SSHKeyPair.fromPem(outer.toPem()),
          throwsA(isA<SSHKeyDecodeError>()),
        );
      },
    );

    test('generates a parseable unencrypted Ed25519 key', () async {
      final (privateKeyPem: pem, :publicKeyBlob) = await generateOpenSshKey(
        kdfRounds: 1,
        keyType: SshKeyType.ed25519,
        comment: 'unit@test',
      );

      expect(pem, startsWith('-----BEGIN OPENSSH PRIVATE KEY-----'));
      expect(pem.trimRight(), endsWith('-----END OPENSSH PRIVATE KEY-----'));

      final keyPairs = SSHKeyPair.fromPem(pem);
      expect(keyPairs, hasLength(1));
      expect(publicKeyBlob, keyPairs.first.toPublicKey().encode());

      final keyPair = keyPairs.first;
      expect(_algorithm(keyPair.toPublicKey().encode()), 'ssh-ed25519');
      // A usable private key can sign.
      expect(keyPair.sign(Uint8List.fromList([1, 2, 3])).encode(), isNotEmpty);
    });

    test('generates a parseable unencrypted RSA key', () async {
      final (privateKeyPem: pem, :publicKeyBlob) = await generateOpenSshKey(
        kdfRounds: 1,
        keyType: SshKeyType.rsa2048,
        comment: 'unit@test',
      );

      final keyPairs = SSHKeyPair.fromPem(pem);
      expect(keyPairs, hasLength(1));
      expect(publicKeyBlob, keyPairs.first.toPublicKey().encode());
      expect(_algorithm(keyPairs.first.toPublicKey().encode()), 'ssh-rsa');
      expect(
        keyPairs.first.sign(Uint8List.fromList([1, 2, 3])).encode(),
        isNotEmpty,
      );
    });

    test('encrypts the key with the passphrase (Ed25519)', () async {
      const passphrase = 'correct horse battery staple';
      final (privateKeyPem: pem, :publicKeyBlob) = await generateOpenSshKey(
        kdfRounds: 1,
        keyType: SshKeyType.ed25519,
        comment: 'unit@test',
        passphrase: passphrase,
      );

      // Encrypted: cannot be parsed without the passphrase.
      expect(SSHKeyPair.isEncryptedPem(pem), isTrue);
      expect(_bcryptRounds(pem), 1);
      expect(() => SSHKeyPair.fromPem(pem), throwsA(isA<Object>()));

      // Wrong passphrase is rejected.
      expect(() => SSHKeyPair.fromPem(pem, 'wrong'), throwsA(isA<Object>()));

      // Correct passphrase decrypts to a usable key.
      final keyPairs = SSHKeyPair.fromPem(pem, passphrase);
      expect(keyPairs, hasLength(1));
      expect(publicKeyBlob, keyPairs.first.toPublicKey().encode());
      expect(
        keyPairs.first.sign(Uint8List.fromList([9, 9, 9])).encode(),
        isNotEmpty,
      );
    });

    test('encrypts the key with the passphrase (RSA)', () async {
      const passphrase = 'p@ss with spaces';
      final (privateKeyPem: pem, :publicKeyBlob) = await generateOpenSshKey(
        kdfRounds: 1,
        keyType: SshKeyType.rsa2048,
        comment: 'unit@test',
        passphrase: passphrase,
      );

      expect(SSHKeyPair.isEncryptedPem(pem), isTrue);
      expect(_bcryptRounds(pem), 1);
      expect(() => SSHKeyPair.fromPem(pem, 'nope'), throwsA(isA<Object>()));
      final keyPairs = SSHKeyPair.fromPem(pem, passphrase);
      expect(keyPairs, hasLength(1));
      expect(publicKeyBlob, keyPairs.first.toPublicKey().encode());
    });

    test('produces a different key on each call', () async {
      final a = (await generateOpenSshKey(
        kdfRounds: 1,
        keyType: SshKeyType.ed25519,
        comment: 'unit@test',
      )).privateKeyPem;
      final b = (await generateOpenSshKey(
        kdfRounds: 1,
        keyType: SshKeyType.ed25519,
        comment: 'unit@test',
      )).privateKeyPem;
      expect(a, isNot(equals(b)));
    });

    test('treats an empty passphrase as no passphrase', () async {
      final pem = (await generateOpenSshKey(
        kdfRounds: 1,
        keyType: SshKeyType.ed25519,
        comment: 'unit@test',
        passphrase: '',
      )).privateKeyPem;
      expect(SSHKeyPair.isEncryptedPem(pem), isFalse);
      expect(SSHKeyPair.fromPem(pem), hasLength(1));
    });
  });

  group('OpenSSH interop (real ssh-keygen)', () {
    test(
      'OpenSSH 10.6 reads hybrid keys and signs interoperable certificates',
      () async {
        const algorithm = 'ssh-mldsa44-ed25519';
        const passphrase = 'interop-secret';
        final generated = await generateOpenSshKey(
          keyType: SshKeyType.mlDsa44Ed25519,
          comment: 'test',
          passphrase: passphrase,
          kdfRounds: 1,
        );
        final public = await _sshKeygenPublicKey(
          generated.privateKeyPem,
          passphrase,
        );
        expect(public.split(' ').take(2), [
          algorithm,
          base64Encode(generated.publicKeyBlob),
        ]);
        final dir = await Directory.systemTemp.createTemp('hybrid-cert-');
        addTearDown(() => dir.delete(recursive: true));
        final ca = '${dir.path}/ca';
        final subject = '${dir.path}/subject';
        final created = await Process.run('ssh-keygen', [
          '-q',
          '-t',
          algorithm,
          '-f',
          ca,
          '-N',
          '',
          '-C',
          'authority',
        ]);
        expect(created.exitCode, 0);
        final authority = SSHKeyPair.fromPem(await File(ca).readAsString())
            .single;
        final known = SSHKnownHosts.parse(
          '@cert-authority ${SSHKnownHosts.line('test.example', authority.toPublicKey().encode())}',
        );
        expect(
          known.hostKeyAlgorithms('test.example').first,
          SSHHostkeyType.mlDsa44Ed25519Cert,
        );
        await File('$subject.pub').writeAsString('$public\n');
        for (final host in [true, false]) {
          final signed = await Process.run('ssh-keygen', [
            '-q',
            '-s',
            ca,
            '-I',
            'test',
            if (host) '-h',
            '-n',
            'test.example',
            '$subject.pub',
          ]);
          expect(signed.exitCode, 0);
          final text = await File('$subject-cert.pub').readAsString();
          if (host) {
            final cert = base64Decode(text.split(' ')[1]);
            expect(
              known.verify('test.example', cert),
              SSHKnownHostStatus.known,
            );
            cert[cert.length - 1] ^= 1;
            expect(
              known.verify('test.example', cert),
              isNot(SSHKnownHostStatus.known),
            );
          } else {
            final key = SSHKeyPair.fromPem(
              generated.privateKeyPem,
              passphrase,
            ).single;
            final identity = SSHCertificateIdentity.fromText(key, text);
            expect(identity.type, '$algorithm-cert');
          }
        }
      },
      skip: _hybridKeygenAvailable()
          ? false
          : 'Requires OpenSSH 10.6 hybrid keys',
    );

    test('ssh-keygen accepts an unencrypted Ed25519 key', () async {
      final pem = (await generateOpenSshKey(
        kdfRounds: 1,
        keyType: SshKeyType.ed25519,
        comment: 'unit@test',
      )).privateKeyPem;
      final publicKey = await _sshKeygenPublicKey(pem, '');
      expect(publicKey, startsWith('ssh-ed25519 '));
    }, skip: sshKeygen ? false : 'ssh-keygen not available');

    test(
      'ssh-keygen accepts a passphrase-encrypted key with default KDF rounds',
      () async {
        const passphrase = 'interop-secret';
        final edPem = (await generateOpenSshKey(
          keyType: SshKeyType.ed25519,
          comment: 'unit@test',
          passphrase: passphrase,
        )).privateKeyPem;
        expect(_bcryptRounds(edPem), 16);
        final edPublicKey = await _sshKeygenPublicKey(edPem, passphrase);
        expect(edPublicKey, startsWith('ssh-ed25519 '));

        final rsaPem = (await generateOpenSshKey(
          kdfRounds: 1,
          keyType: SshKeyType.rsa2048,
          comment: 'unit@test',
          passphrase: passphrase,
        )).privateKeyPem;
        expect(_bcryptRounds(rsaPem), 1);
        final rsaPublicKey = await _sshKeygenPublicKey(rsaPem, passphrase);
        expect(rsaPublicKey, startsWith('ssh-rsa '));
      },
      skip: sshKeygen ? false : 'ssh-keygen not available',
    );
  });
}
