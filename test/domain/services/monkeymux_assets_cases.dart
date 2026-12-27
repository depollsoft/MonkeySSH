// ignore_for_file: public_member_api_docs

import 'dart:convert' show utf8;
import 'dart:io' show File;

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';

/// Reads `monkeyMuxVersion` from the MonkeyMux helper source.
String _compiledMonkeyMuxVersion() {
  final source = File('remote/monkeymux/main.go').readAsStringSync();
  final match = RegExp(
    r'^\s*monkeyMuxVersion\s*=\s*"([^"]+)"',
    multiLine: true,
  ).firstMatch(source);
  expect(
    match,
    isNotNull,
    reason: 'monkeyMuxVersion not found in remote/monkeymux/main.go',
  );
  return match!.group(1)!;
}

bool _containsBytes(List<int> haystack, List<int> needle) {
  if (needle.isEmpty || needle.length > haystack.length) {
    return false;
  }
  for (var start = 0; start <= haystack.length - needle.length; start++) {
    var matched = true;
    for (var offset = 0; offset < needle.length; offset++) {
      if (haystack[start + offset] != needle[offset]) {
        matched = false;
        break;
      }
    }
    if (matched) {
      return true;
    }
  }
  return false;
}

MonkeyMuxInstallerService _installer(
  MonkeyMuxManifest manifest, [
  AssetBundle? assetBundle,
]) => MonkeyMuxInstallerService(
  manifestFuture: Future.value(manifest),
  remoteFileService: const RemoteFileService(),
  assetBundle: assetBundle,
);

class _BytesAssetBundle extends CachingAssetBundle {
  _BytesAssetBundle(this._bytes);

  final Uint8List _bytes;

  @override
  Future<ByteData> load(String key) async {
    loads++;
    return ByteData.sublistView(_bytes);
  }

  int loads = 0;
}

/// Registers tests from monkeymux_assets_test.dart.
void registerDomainServicesMonkeymuxAssetsTests() {
  group('monkeymux_assets', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    late MonkeyMuxManifest manifest;
    late Map<String, Uint8List> helpers;
    setUpAll(() async {
      manifest = await MonkeyMuxManifest.load();
      final installer = _installer(manifest);
      helpers = {
        for (final entry in manifest.entries)
          entry.platform: await installer.loadAssetBytes(entry),
      };
    });

    test('bundled MonkeyMux assets match the manifest', () {
      expect(helpers, hasLength(6));
      for (final entry in manifest.entries) {
        expect(entry.encoding, 'xz', reason: entry.platform);
        expect(
          sha256.convert(helpers[entry.platform]!).toString(),
          entry.sha256,
          reason: entry.platform,
        );
      }
    });

    // The helper only restarts a running server when the running version differs
    // from its compiled `monkeyMuxVersion`, while the app decides whether to
    // offer "update and restore" from the manifest version. When those drift the
    // app offers an update that the helper treats as a no-op, so the prompt
    // reappears on every connect and never applies.
    test('manifest version matches the compiled MonkeyMux helper version', () {
      expect(
        manifest.version,
        _compiledMonkeyMuxVersion(),
        reason:
            'assets/monkeymux/manifest.json is out of step with monkeyMuxVersion '
            'in remote/monkeymux/main.go. Bump monkeyMuxVersion and rebuild with '
            'scripts/build_monkeymux_assets.sh.',
      );
    });

    test('bundled MonkeyMux binaries report the manifest version', () {
      final versionBytes = utf8.encode(manifest.version);

      expect(helpers, hasLength(6));
      for (final MapEntry(key: platform, value: binary) in helpers.entries) {
        expect(
          _containsBytes(binary, versionBytes),
          isTrue,
          reason:
              '$platform does not embed manifest version '
              '${manifest.version}. Rebuild the assets with '
              'scripts/build_monkeymux_assets.sh after bumping monkeyMuxVersion.',
        );
      }
    });

    test('overlapping requests for the same member use one decode', () async {
      final entry = manifest.entryForPlatform('linux-arm64')!;
      final archive = Uint8List.sublistView(await rootBundle.load(entry.asset));
      final bundle = _BytesAssetBundle(archive);
      final loader = _installer(manifest, bundle);
      final values = await Future.wait([
        loader.loadAssetBytes(entry),
        loader.loadAssetBytes(entry),
      ]);
      expect(bundle.loads, 1);
      expect(identical(values[0], values[1]), isTrue);
      expect(() => values.first[0] = 0, throwsUnsupportedError);
      await loader.loadAssetBytes(entry);
      expect(bundle.loads, 2);
    });

    test('damaged archives and wrong positions never give a helper', () async {
      final entry = manifest.entryForPlatform('darwin-arm64')!;
      final archive = Uint8List.sublistView(await rootBundle.load(entry.asset));
      expect(entry.offset, greaterThan(0));

      Future<Uint8List> load(Uint8List bytes, {int? offset, int? size}) =>
          _installer(manifest, _BytesAssetBundle(bytes)).loadAssetBytes(
            MonkeyMuxManifestEntry(
              platform: entry.platform,
              asset: entry.asset,
              encoding: entry.encoding,
              offset: offset ?? entry.offset,
              archiveSha256: entry.archiveSha256,
              size: size ?? entry.size,
              sha256: entry.sha256,
            ),
          );

      expect(await load(archive), helpers[entry.platform]);
      final corrupt = Uint8List.fromList(archive);
      corrupt[archive.length ~/ 3] ^= 0xff;
      for (final (name, attempt) in [
        (
          'last byte missing',
          () => load(Uint8List.sublistView(archive, 0, archive.length - 1)),
        ),
        ('appended bytes', () => load(Uint8List.fromList([...archive, 0]))),
        ('empty', () => load(Uint8List(0))),
        (
          'truncated',
          () => load(Uint8List.sublistView(archive, 0, archive.length ~/ 3)),
        ),
        ('corrupt', () => load(corrupt)),
        ('shifted', () => load(archive, offset: entry.offset + 1)),
        ('negative offset', () => load(archive, offset: -1)),
        ('past the end', () => load(archive, offset: 1 << 40)),
        ('short', () => load(archive, size: entry.size - 1)),
        ('negative size', () => load(archive, size: -1)),
        ('oversized', () => load(archive, size: 1 << 40)),
      ]) {
        await expectLater(
          attempt(),
          throwsA(isA<MonkeyMuxInstallException>()),
          reason: name,
        );
      }
    });
  });
}
