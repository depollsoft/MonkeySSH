import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

import 'acp_provider.dart';
import 'agent_catalog.dart';

/// Default HTTPS endpoint for the Official ACP Registry catalog.
final Uri defaultAcpRegistryUri = Uri.https(
  'cdn.agentclientprotocol.com',
  '/registry/v1/latest/registry.json',
);

/// Prefix applied to custom provider IDs derived from ACP Registry agents.
const acpRegistryCustomProviderIdPrefix = 'registry-';

/// Relative POSIX directory below `$HOME` where verified registry binaries are
/// extracted.
const acpRegistryBinaryInstallRoot = '.local/share/monkeyssh/acp-registry';

const _listEquality = ListEquality<String>();
const _mapEquality = MapEquality<String, String>();
const _binaryMapEquality = MapEquality<String, AcpRegistryBinaryTarget>();

// Strict allowlists rejecting shell metacharacters, path separators and
// control characters.
final _registryIdPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$');
final _registryVersionPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$');
final _sha256HexPattern = RegExp(r'^[0-9a-fA-F]{64}$');
final _whitespaceOrControlPattern = RegExp(r'[\x00-\x1F\x7F\s]');
final _unsafeTextPattern = RegExp(
  r'[\x00-\x1F\x7F-\x9F\u2028\u2029]|\p{Cf}',
  unicode: true,
);
final _invisibleTextPattern = RegExp(
  r'\p{Default_Ignorable_Code_Point}|\u2800',
  unicode: true,
);
final _windowsDrivePattern = RegExp('^[A-Za-z]:');

/// Distribution channel offered by an ACP Registry agent.
enum AcpRegistryDistributionKind {
  /// Executed via `npx --yes <package> [args...]`.
  npx,

  /// Executed via `uvx <package> [args...]`.
  uvx,

  /// Downloaded and extracted as a platform-specific binary archive.
  binary,
}

/// Returns whether [value] is a safe `https://` URL accepted for registry
/// metadata and binary archives.
///
/// Rejects `http://`, `file://`, `javascript:`, embedded credentials, control
/// characters, whitespace, and missing hosts.
bool isValidAcpRegistryHttpsUrl(String value) =>
    _tryValidateHttpsUrl(value) != null;

/// Validates and returns [value] as an `https://` URL string, or throws a
/// [FormatException] when invalid.
String validateAcpRegistryHttpsUrl(String value, {required String fieldName}) {
  final validated = _tryValidateHttpsUrl(value);
  if (validated == null) {
    throw FormatException('$fieldName must be a valid https:// URL.');
  }
  return validated;
}

String? _tryValidateHttpsUrl(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || _whitespaceOrControlPattern.hasMatch(trimmed)) {
    return null;
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      uri.scheme.toLowerCase() != 'https' ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  return trimmed;
}

/// Validates a registry agent ID against shell metacharacters and path
/// traversal.
String validateAcpRegistryId(String id) {
  final trimmed = id.trim();
  if (trimmed.isEmpty ||
      trimmed.contains('..') ||
      !_registryIdPattern.hasMatch(trimmed)) {
    throw const FormatException(
      'Registry agent ID contains unsupported or unsafe characters.',
    );
  }
  return trimmed;
}

/// Validates a registry agent version against shell metacharacters and path
/// traversal.
String validateAcpRegistryVersion(String version) {
  final trimmed = version.trim();
  if (trimmed.isEmpty ||
      trimmed.contains('..') ||
      !_registryVersionPattern.hasMatch(trimmed)) {
    throw const FormatException(
      'Registry agent version contains unsupported or unsafe characters.',
    );
  }
  return trimmed;
}

/// Validates and normalizes an optional SHA-256 hex digest to lowercase.
String? validateAcpRegistrySha256(String? sha256) {
  if (sha256 == null) return null;
  final trimmed = sha256.trim();
  if (!_sha256HexPattern.hasMatch(trimmed)) {
    throw const FormatException(
      'Binary target sha256 must be a 64-character hexadecimal string.',
    );
  }
  return trimmed.toLowerCase();
}

/// Validates a binary target's relative `cmd` path and returns its normalized
/// POSIX relative path (without leading `./`).
///
/// Rejects absolute paths, `~`, Windows drive prefixes, `..` traversal
/// segments, empty segments, and control or invisible characters.
String validateAcpRegistryBinaryCmd(String cmd) {
  final trimmed = cmd.trim();
  if (trimmed.isEmpty ||
      _unsafeTextPattern.hasMatch(trimmed) ||
      _invisibleTextPattern.hasMatch(trimmed)) {
    throw const FormatException('Binary target cmd must be a safe path.');
  }
  final normalized = trimmed.replaceAll(r'\', '/');
  if (normalized.startsWith('/') ||
      normalized.startsWith('~') ||
      _windowsDrivePattern.hasMatch(normalized)) {
    throw const FormatException(
      'Binary target cmd must be relative to the archive directory.',
    );
  }
  final rawSegments = normalized.split('/');
  final segments = <String>[];
  var leadingDotPhase = true;
  for (final segment in rawSegments) {
    if (segment == '.' && leadingDotPhase) {
      continue;
    }
    leadingDotPhase = false;
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw const FormatException(
        'Binary target cmd must stay inside the install directory.',
      );
    }
    segments.add(segment);
  }
  if (segments.isEmpty) {
    throw const FormatException('Binary target cmd must name an executable.');
  }
  return segments.join('/');
}

/// Whether [platformKey] identifies a Windows binary distribution target
/// (for example `windows-x86_64` or `windows-aarch64`).
bool isWindowsAcpRegistryPlatformKey(String platformKey) =>
    platformKey.trim().toLowerCase().startsWith('windows-');

/// Maps an operating system and CPU architecture to an ACP Registry binary
/// platform key.
///
/// Recognizes `Darwin`/`macOS`, `Linux`, and `Windows` paired with
/// `arm64`/`aarch64` or `x86_64`/`amd64`/`x64`, returning keys such as
/// `darwin-aarch64`, `darwin-x86_64`, `linux-aarch64`, `linux-x86_64`,
/// `linux-aarch64-musl`, `linux-x86_64-musl`, `windows-aarch64`, and
/// `windows-x86_64`. Returns `null` when either input is unrecognized.
String? resolveAcpRegistryPlatformKey(
  String os,
  String arch, {
  bool musl = false,
}) {
  final normalizedOs = _normalizeOs(os);
  final normalizedArch = _normalizeArch(arch);
  if (normalizedOs == null || normalizedArch == null) {
    return null;
  }
  if (normalizedOs == 'linux' && musl) {
    return 'linux-$normalizedArch-musl';
  }
  return '$normalizedOs-$normalizedArch';
}

String? _normalizeOs(String os) {
  final value = os.trim().toLowerCase();
  if (value == 'darwin' || value == 'macos' || value == 'osx') {
    return 'darwin';
  }
  if (value == 'linux') {
    return 'linux';
  }
  if (value == 'windows' ||
      value == 'win32' ||
      value == 'win64' ||
      value.startsWith('mingw') ||
      value.startsWith('msys') ||
      value.startsWith('cygwin')) {
    return 'windows';
  }
  return null;
}

String? _normalizeArch(String arch) {
  final value = arch.trim().toLowerCase();
  if (value == 'arm64' || value == 'aarch64') {
    return 'aarch64';
  }
  if (value == 'x86_64' || value == 'amd64' || value == 'x64') {
    return 'x86_64';
  }
  return null;
}

/// Derives a valid, unique custom provider ID for a registry [agentId].
///
/// IDs conform to [validateAcpCustomProviderId] (`a-z`, `0-9`, `.`, `_`, `-`,
/// at most [acpCustomProviderIdMaxLength] characters) and never collide with
/// [takenIds] or [acpReservedCustomProviderIds].
String suggestAcpRegistryCustomProviderId(
  String agentId, {
  Set<String> takenIds = const <String>{},
}) {
  var slug = agentId
      .toLowerCase()
      .replaceAll(RegExp('[^a-z0-9._-]+'), '-')
      .replaceAll(RegExp(r'^[-._]+|[-._]+$'), '');
  if (slug.isEmpty) {
    slug = 'agent';
  }
  var base = '$acpRegistryCustomProviderIdPrefix$slug';
  if (base.length > acpCustomProviderIdMaxLength) {
    base = base
        .substring(0, acpCustomProviderIdMaxLength)
        .replaceAll(RegExp(r'[-._]+$'), '');
  }
  var candidate = base;
  for (
    var suffix = 2;
    takenIds.contains(candidate) ||
        acpReservedCustomProviderIds.contains(candidate);
    suffix++
  ) {
    final suffixText = '-$suffix';
    final maxBaseLength = acpCustomProviderIdMaxLength - suffixText.length;
    final trimmedBase = base.length > maxBaseLength
        ? base.substring(0, maxBaseLength).replaceAll(RegExp(r'[-._]+$'), '')
        : base;
    candidate = '$trimmedBase$suffixText';
  }
  return validateAcpCustomProviderId(candidate);
}

/// Default POSIX path where [buildAcpRegistryBinaryInstallCommand] extracts a
/// registry binary executable.
String defaultAcpRegistryBinaryExecutablePath({
  required String agentId,
  required String version,
  required String relativeCmd,
}) {
  final safeId = validateAcpRegistryId(agentId);
  final safeVersion = validateAcpRegistryVersion(version);
  final safeCmd = validateAcpRegistryBinaryCmd(relativeCmd);
  return '~/$acpRegistryBinaryInstallRoot/$safeId/$safeVersion/$safeCmd';
}

/// Package-runner (`npx` or `uvx`) distribution target for a registry agent.
@immutable
final class AcpRegistryPackageTarget {
  /// Creates an immutable package distribution target.
  AcpRegistryPackageTarget({
    required this.package,
    List<String> args = const <String>[],
    Map<String, String> env = const <String, String>{},
  }) : args = List<String>.unmodifiable(args),
       env = Map<String, String>.unmodifiable(env);

  /// Parses and validates a package target from JSON.
  factory AcpRegistryPackageTarget.fromJson(Object? json) {
    final map = _expectJsonObject(json, 'Package distribution target');
    final package = _expectSafeNonEmptyString(
      map['package'],
      fieldName: 'package',
    );
    final args = _parseStringList(map['args'], fieldName: 'args');
    final env = _parseEnvMap(map['env'], fieldName: 'env');
    return AcpRegistryPackageTarget(package: package, args: args, env: env);
  }

  /// Package specifier passed to `npx` or `uvx`.
  final String package;

  /// Additional command-line arguments appended after [package].
  final List<String> args;

  /// Environment variable hints published by the registry.
  final Map<String, String> env;

  /// Serializes this target to registry JSON format.
  Map<String, Object?> toJson() => <String, Object?>{
    'package': package,
    if (args.isNotEmpty) 'args': args,
    if (env.isNotEmpty) 'env': env,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpRegistryPackageTarget &&
          package == other.package &&
          _listEquality.equals(args, other.args) &&
          _mapEquality.equals(env, other.env);

  @override
  int get hashCode =>
      Object.hash(package, _listEquality.hash(args), _mapEquality.hash(env));

  @override
  String toString() =>
      'AcpRegistryPackageTarget(argCount: ${args.length}, '
      'envCount: ${env.length})';
}

/// Archive-backed binary distribution target for a single platform.
@immutable
final class AcpRegistryBinaryTarget {
  /// Creates an immutable binary distribution target.
  AcpRegistryBinaryTarget({
    required this.archive,
    required this.cmd,
    List<String> args = const <String>[],
    Map<String, String> env = const <String, String>{},
    this.sha256,
  }) : args = List<String>.unmodifiable(args),
       env = Map<String, String>.unmodifiable(env);

  /// Parses and validates a binary target from JSON.
  factory AcpRegistryBinaryTarget.fromJson(Object? json) {
    final map = _expectJsonObject(json, 'Binary distribution target');
    final rawArchive = map['archive'];
    if (rawArchive is! String) {
      throw const FormatException('Binary target archive must be a string.');
    }
    final archive = validateAcpRegistryHttpsUrl(
      rawArchive,
      fieldName: 'archive',
    );
    final rawCmd = map['cmd'];
    if (rawCmd is! String) {
      throw const FormatException('Binary target cmd must be a string.');
    }
    validateAcpRegistryBinaryCmd(rawCmd);
    final rawSha256 = map['sha256'];
    if (rawSha256 != null && rawSha256 is! String) {
      throw const FormatException('Binary target sha256 must be a string.');
    }
    final sha256 = validateAcpRegistrySha256(rawSha256 as String?);
    final args = _parseStringList(map['args'], fieldName: 'args');
    final env = _parseEnvMap(map['env'], fieldName: 'env');
    return AcpRegistryBinaryTarget(
      archive: archive,
      cmd: rawCmd.trim(),
      args: args,
      env: env,
      sha256: sha256,
    );
  }

  /// HTTPS URL of the release archive (`.tar.gz`, `.tgz`, or `.zip`).
  final String archive;

  /// Relative path to the executable inside the extracted archive.
  final String cmd;

  /// Additional command-line arguments appended when launching [cmd].
  final List<String> args;

  /// Environment variable hints published by the registry.
  final Map<String, String> env;

  /// Optional lowercase 64-character hex SHA-256 digest of [archive].
  final String? sha256;

  /// Normalized relative POSIX path for [cmd], validated to stay within the
  /// extraction directory.
  String get normalizedRelativeCmd => validateAcpRegistryBinaryCmd(cmd);

  /// Whether [archive] ends with a POSIX-extractable extension (`.tar.gz`,
  /// `.tgz`, or `.zip`).
  bool get supportsPosixArchiveInstall {
    final path = Uri.tryParse(archive)?.path.toLowerCase() ?? '';
    return path.endsWith('.tar.gz') ||
        path.endsWith('.tgz') ||
        path.endsWith('.zip');
  }

  /// Whether [archive] ends with a Windows PowerShell-extractable extension
  /// (`.zip`).
  bool get supportsWindowsArchiveInstall {
    final path = Uri.tryParse(archive)?.path.toLowerCase() ?? '';
    return path.endsWith('.zip');
  }

  /// Whether MonkeySSH can generate an automatic host install script for
  /// [platformKey].
  bool supportsInstallForPlatform(String? platformKey) =>
      platformKey != null && isWindowsAcpRegistryPlatformKey(platformKey)
      ? supportsWindowsArchiveInstall
      : supportsPosixArchiveInstall;

  /// Serializes this target to registry JSON format.
  Map<String, Object?> toJson() => <String, Object?>{
    'archive': archive,
    'cmd': cmd,
    if (args.isNotEmpty) 'args': args,
    if (env.isNotEmpty) 'env': env,
    if (sha256 != null) 'sha256': sha256,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpRegistryBinaryTarget &&
          archive == other.archive &&
          cmd == other.cmd &&
          _listEquality.equals(args, other.args) &&
          _mapEquality.equals(env, other.env) &&
          sha256 == other.sha256;

  @override
  int get hashCode => Object.hash(
    archive,
    cmd,
    _listEquality.hash(args),
    _mapEquality.hash(env),
    sha256,
  );

  @override
  String toString() =>
      'AcpRegistryBinaryTarget(hasSha256: ${sha256 != null}, '
      'argCount: ${args.length})';
}

/// Available distribution channels for an [AcpRegistryAgent].
@immutable
final class AcpRegistryDistribution {
  /// Creates an immutable distribution specification.
  AcpRegistryDistribution({
    this.npx,
    this.uvx,
    Map<String, AcpRegistryBinaryTarget> binaries =
        const <String, AcpRegistryBinaryTarget>{},
  }) : binaries = Map<String, AcpRegistryBinaryTarget>.unmodifiable(binaries);

  /// Parses and validates an agent's `distribution` object from JSON.
  factory AcpRegistryDistribution.fromJson(Object? json) {
    final map = _expectJsonObject(json, 'distribution');
    final npx = map['npx'] == null
        ? null
        : AcpRegistryPackageTarget.fromJson(map['npx']);
    final uvx = map['uvx'] == null
        ? null
        : AcpRegistryPackageTarget.fromJson(map['uvx']);
    final binaries = <String, AcpRegistryBinaryTarget>{};
    final rawBinary = map['binary'];
    if (rawBinary != null) {
      final binaryMap = _expectJsonObject(rawBinary, 'distribution.binary');
      for (final entry in binaryMap.entries) {
        final platformKey = validateAcpRegistryId(entry.key);
        binaries[platformKey] = AcpRegistryBinaryTarget.fromJson(entry.value);
      }
    }
    return AcpRegistryDistribution(npx: npx, uvx: uvx, binaries: binaries);
  }

  /// Optional `npx` package runner target.
  final AcpRegistryPackageTarget? npx;

  /// Optional `uvx` package runner target.
  final AcpRegistryPackageTarget? uvx;

  /// Platform-keyed archive binary targets (for example `darwin-aarch64`).
  final Map<String, AcpRegistryBinaryTarget> binaries;

  /// Supported distribution channels present on this agent, in preferred
  /// display order.
  List<AcpRegistryDistributionKind> get availableKinds => [
    if (npx != null) AcpRegistryDistributionKind.npx,
    if (uvx != null) AcpRegistryDistributionKind.uvx,
    if (binaries.isNotEmpty) AcpRegistryDistributionKind.binary,
  ];

  /// Whether at least one MonkeySSH-supported distribution channel exists.
  bool get hasSupportedDistribution =>
      npx != null || uvx != null || binaries.isNotEmpty;

  /// Whether at least one binary target publishes a SHA-256 checksum.
  bool get hasVerifiedBinary =>
      binaries.values.any((target) => target.sha256 != null);

  /// Resolves the best binary target for [os] and [arch], or `null` when none
  /// matches.
  ///
  /// On non-musl Linux hosts, falls back to the static `-musl` target when the
  /// glibc target is absent.
  AcpRegistryBinaryTarget? binaryTargetForPlatform(
    String os,
    String arch, {
    bool musl = false,
  }) {
    final key = resolveAcpRegistryPlatformKey(os, arch, musl: musl);
    if (key == null) return null;
    final exact = binaries[key];
    if (exact != null) return exact;
    if (!musl && key.startsWith('linux-')) {
      return binaries['$key-musl'];
    }
    return null;
  }

  /// Serializes this distribution to registry JSON format.
  Map<String, Object?> toJson() => <String, Object?>{
    if (npx != null) 'npx': npx!.toJson(),
    if (uvx != null) 'uvx': uvx!.toJson(),
    if (binaries.isNotEmpty)
      'binary': {
        for (final entry in binaries.entries) entry.key: entry.value.toJson(),
      },
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpRegistryDistribution &&
          npx == other.npx &&
          uvx == other.uvx &&
          _binaryMapEquality.equals(binaries, other.binaries);

  @override
  int get hashCode => Object.hash(npx, uvx, _binaryMapEquality.hash(binaries));

  @override
  String toString() =>
      'AcpRegistryDistribution(npx: ${npx != null}, uvx: ${uvx != null}, '
      'binaryTargets: ${binaries.length})';
}

/// One agent entry from the Official ACP Registry.
@immutable
final class AcpRegistryAgent {
  /// Creates an immutable registry agent model.
  AcpRegistryAgent({
    required this.id,
    required this.name,
    required this.version,
    required this.description,
    required this.distribution,
    this.repository,
    this.website,
    List<String> authors = const <String>[],
    this.license = '',
    this.licenseUrl,
    this.iconUrl,
  }) : authors = List<String>.unmodifiable(authors);

  /// Parses and validates an agent entry from registry JSON.
  factory AcpRegistryAgent.fromJson(Object? json) {
    final map = _expectJsonObject(json, 'Registry agent');
    final rawId = map['id'];
    if (rawId is! String) {
      throw const FormatException('Registry agent id must be a string.');
    }
    final id = validateAcpRegistryId(rawId);

    // The registry lists Claude Code as "Claude Agent".
    final name = _currentRegistryLabel(
      _expectSafeNonEmptyString(map['name'], fieldName: 'name'),
    );

    final rawVersion = map['version'];
    if (rawVersion is! String) {
      throw const FormatException('Registry agent version must be a string.');
    }
    final version = validateAcpRegistryVersion(rawVersion);

    final description = _parseOptionalDisplayString(
      map['description'],
      fieldName: 'description',
    );
    final repository = _parseOptionalHttpsUrl(
      map['repository'],
      fieldName: 'repository',
    );
    final website = _parseOptionalHttpsUrl(
      map['website'],
      fieldName: 'website',
    );
    final authors = _parseStringList(
      map['authors'],
      fieldName: 'authors',
      allowEmptyItems: false,
    );
    final license = _parseOptionalDisplayString(
      map['license'],
      fieldName: 'license',
    );
    final licenseUrl = _parseOptionalHttpsUrl(
      map['license_url'] ?? map['licenseUrl'],
      fieldName: 'license_url',
    );
    final iconUrl = _parseOptionalHttpsUrl(
      map['icon'] ?? map['iconUrl'],
      fieldName: 'icon',
    );
    final distribution = AcpRegistryDistribution.fromJson(map['distribution']);
    if (!distribution.hasSupportedDistribution) {
      throw const FormatException(
        'Registry agent has no supported distribution channel.',
      );
    }

    return AcpRegistryAgent(
      id: id,
      name: name,
      version: version,
      description: description,
      repository: repository,
      website: website,
      authors: authors,
      license: license,
      licenseUrl: licenseUrl,
      iconUrl: iconUrl,
      distribution: distribution,
    );
  }

  /// Stable registry identifier (for example `claude-acp`).
  final String id;

  /// Human-readable display name.
  final String name;

  /// Published version string.
  final String version;

  /// Short summary shown in the registry browser.
  final String description;

  /// Optional validated `https://` source repository URL.
  final String? repository;

  /// Optional validated `https://` homepage URL.
  final String? website;

  /// Publisher or maintainer names.
  final List<String> authors;

  /// License identifier or label.
  final String license;

  /// Optional validated `https://` license document URL.
  final String? licenseUrl;

  /// Optional validated `https://` SVG/image icon URL.
  final String? iconUrl;

  /// Available package and binary distribution channels.
  final AcpRegistryDistribution distribution;

  /// Converts this registry entry into an **unapproved**
  /// [AcpCustomProviderDefinition] for [distributionKind].
  ///
  /// Always reuses [AcpCustomProviderDefinition.create] validation and leaves
  /// command approval (`approval == null`) to the user review sheet.
  AcpCustomProviderDefinition toCustomProviderDefinition({
    required AcpRegistryDistributionKind distributionKind,
    String? platformKey,
    String? installedBinaryPath,
    Set<String> takenIds = const <String>{},
    AcpCustomProviderCwdPolicy cwdPolicy =
        AcpCustomProviderCwdPolicy.chosenDirectory,
    DateTime? now,
  }) {
    final AcpLaunchCommand launchCommand;
    final Iterable<String> environmentVariableNames;

    switch (distributionKind) {
      case AcpRegistryDistributionKind.npx:
        final target = distribution.npx;
        if (target == null) {
          throw const FormatException(
            'This agent does not provide an npx distribution.',
          );
        }
        launchCommand = AcpLaunchCommand(
          executable: 'npx',
          arguments: ['--yes', target.package, ...target.args],
        );
        environmentVariableNames = target.env.keys;
      case AcpRegistryDistributionKind.uvx:
        final target = distribution.uvx;
        if (target == null) {
          throw const FormatException(
            'This agent does not provide a uvx distribution.',
          );
        }
        launchCommand = AcpLaunchCommand(
          executable: 'uvx',
          arguments: [target.package, ...target.args],
        );
        environmentVariableNames = target.env.keys;
      case AcpRegistryDistributionKind.binary:
        AcpRegistryBinaryTarget? target;
        if (platformKey != null) {
          target = distribution.binaries[platformKey];
          if (target == null) {
            throw const FormatException(
              'Selected binary platform target is not available for this '
              'agent.',
            );
          }
        } else if (distribution.binaries.isNotEmpty) {
          target = distribution.binaries.values.first;
        }
        final explicitPath = installedBinaryPath?.trim();
        if (target == null && (explicitPath == null || explicitPath.isEmpty)) {
          throw const FormatException(
            'This agent does not provide a binary distribution.',
          );
        }
        if (explicitPath == null || explicitPath.isEmpty) {
          throw const FormatException(
            'Run the install command on your host, then paste the printed '
            'absolute executable path.',
          );
        }
        if (explicitPath == '~' ||
            explicitPath.startsWith('~/') ||
            explicitPath.startsWith(r'~\')) {
          throw const FormatException(
            'Enter the absolute executable path printed by the installer '
            'instead of a ~/ path.',
          );
        }
        launchCommand = AcpLaunchCommand(
          executable: explicitPath,
          arguments: target?.args ?? const <String>[],
        );
        environmentVariableNames = target?.env.keys ?? const <String>[];
    }

    return AcpCustomProviderDefinition.create(
      id: suggestAcpRegistryCustomProviderId(id, takenIds: takenIds),
      label: name,
      launchCommand: launchCommand,
      environmentVariableNames: environmentVariableNames,
      cwdPolicy: cwdPolicy,
      now: now,
    );
  }

  /// Whether this agent matches a multi-term search [query] against its name,
  /// ID, description, or authors.
  bool matchesQuery(String query) {
    final normalized = query.trim().toLowerCase();
    if (normalized.isEmpty) return true;
    final terms = normalized
        .split(RegExp(r'\s+'))
        .where((term) => term.isNotEmpty);
    final haystack = <String>[
      name.toLowerCase(),
      id.toLowerCase(),
      description.toLowerCase(),
      for (final author in authors) author.toLowerCase(),
    ];
    return terms.every((term) => haystack.any((field) => field.contains(term)));
  }

  /// Serializes this agent to registry JSON format.
  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'version': version,
    'description': description,
    if (repository != null) 'repository': repository,
    if (website != null) 'website': website,
    'authors': authors,
    'license': license,
    if (licenseUrl != null) 'license_url': licenseUrl,
    if (iconUrl != null) 'icon': iconUrl,
    'distribution': distribution.toJson(),
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpRegistryAgent &&
          id == other.id &&
          name == other.name &&
          version == other.version &&
          description == other.description &&
          repository == other.repository &&
          website == other.website &&
          _listEquality.equals(authors, other.authors) &&
          license == other.license &&
          licenseUrl == other.licenseUrl &&
          iconUrl == other.iconUrl &&
          distribution == other.distribution;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    version,
    description,
    repository,
    website,
    _listEquality.hash(authors),
    license,
    licenseUrl,
    iconUrl,
    distribution,
  );

  @override
  String toString() =>
      'AcpRegistryAgent(version: $version, '
      'channels: ${distribution.availableKinds.length})';
}

/// Top-level Official ACP Registry catalog.
@immutable
final class AcpRegistryCatalog {
  /// Creates an immutable registry catalog.
  AcpRegistryCatalog({
    required this.version,
    required List<AcpRegistryAgent> agents,
    this.skippedAgentCount = 0,
  }) : agents = List<AcpRegistryAgent>.unmodifiable(agents);

  /// Parses and validates a registry catalog JSON payload.
  ///
  /// When [skipInvalidAgents] is `false` (the default), any invalid agent entry
  /// throws a [FormatException]. When `true`, malformed or unsupported agent
  /// entries are skipped and counted in [skippedAgentCount], while a non-empty
  /// `agents` array containing zero valid entries still throws.
  factory AcpRegistryCatalog.fromJson(
    Object? json, {
    bool skipInvalidAgents = false,
  }) {
    final map = _expectJsonObject(json, 'ACP Registry catalog');
    final rawVersion = map['version'];
    if (rawVersion is! String) {
      throw const FormatException('Registry catalog version must be a string.');
    }
    final version = validateAcpRegistryVersion(rawVersion);
    final rawAgents = map['agents'];
    if (rawAgents is! List<Object?>) {
      throw const FormatException('Registry catalog agents must be a list.');
    }

    final agents = <AcpRegistryAgent>[];
    final seenIds = <String>{};
    var skippedCount = 0;

    for (final rawAgent in rawAgents) {
      try {
        final agent = AcpRegistryAgent.fromJson(rawAgent);
        if (!seenIds.add(agent.id)) {
          throw const FormatException('Duplicate registry agent ID.');
        }
        agents.add(agent);
      } on FormatException {
        if (!skipInvalidAgents) rethrow;
        skippedCount += 1;
      }
    }

    if (skipInvalidAgents && rawAgents.isNotEmpty && agents.isEmpty) {
      throw const FormatException(
        'Registry catalog contained no valid agents.',
      );
    }

    return AcpRegistryCatalog(
      version: version,
      agents: agents,
      skippedAgentCount: skippedCount,
    );
  }

  /// Registry catalog schema version (for example `1.0.0`).
  final String version;

  /// Validated agents in catalog order.
  final List<AcpRegistryAgent> agents;

  /// Number of entries skipped when parsed with `skipInvalidAgents: true`.
  final int skippedAgentCount;

  /// Returns agents matching [query] across name, ID, description, and authors.
  List<AcpRegistryAgent> search(String query) {
    if (query.trim().isEmpty) return agents;
    return [
      for (final agent in agents)
        if (agent.matchesQuery(query)) agent,
    ];
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpRegistryCatalog &&
          version == other.version &&
          skippedAgentCount == other.skippedAgentCount &&
          const ListEquality<AcpRegistryAgent>().equals(agents, other.agents);

  @override
  int get hashCode => Object.hash(
    version,
    skippedAgentCount,
    const ListEquality<AcpRegistryAgent>().hash(agents),
  );

  @override
  String toString() =>
      'AcpRegistryCatalog(version: $version, agentCount: ${agents.length}, '
      'skippedCount: $skippedAgentCount)';
}

/// The app's own name for a built-in agent listed as [label], ignoring case.
String _currentRegistryLabel(String label) {
  final trimmed = label.trim();
  final normalized = trimmed.toLowerCase();
  for (final AgentDescriptor(:identity) in agentCatalog) {
    if (identity.label.toLowerCase() == normalized ||
        identity.legacyLabels.any(
          (legacyLabel) => legacyLabel.toLowerCase() == normalized,
        )) {
      return identity.label;
    }
  }
  return trimmed;
}

/// Returns whether [agent] is already represented in [existingProviders].
bool isAcpRegistryAgentConfigured(
  AcpRegistryAgent agent,
  Iterable<AcpCustomProviderDefinition> existingProviders,
) {
  final expectedRegistryId = suggestAcpRegistryCustomProviderId(agent.id);
  final normalizedId = agent.id.toLowerCase();
  final normalizedName = _currentRegistryLabel(agent.name).toLowerCase();
  final installMarker = '/$acpRegistryBinaryInstallRoot/${agent.id}/';

  AcpLaunchCommand? npxCommand;
  if (agent.distribution.npx case final npxTarget?) {
    npxCommand = AcpLaunchCommand(
      executable: 'npx',
      arguments: ['--yes', npxTarget.package, ...npxTarget.args],
    );
  }
  AcpLaunchCommand? uvxCommand;
  if (agent.distribution.uvx case final uvxTarget?) {
    uvxCommand = AcpLaunchCommand(
      executable: 'uvx',
      arguments: [uvxTarget.package, ...uvxTarget.args],
    );
  }

  for (final provider in existingProviders) {
    final providerId = provider.id.toLowerCase();
    if (providerId == expectedRegistryId || providerId == normalizedId) {
      return true;
    }
    if (_currentRegistryLabel(provider.label).toLowerCase() == normalizedName) {
      return true;
    }
    if (npxCommand != null && provider.launchCommand == npxCommand) {
      return true;
    }
    if (uvxCommand != null && provider.launchCommand == uvxCommand) {
      return true;
    }
    final normalizedExecutable = provider.launchCommand.executable.replaceAll(
      r'\',
      '/',
    );
    if (normalizedExecutable.contains(installMarker) ||
        normalizedExecutable.contains('/monkeyssh/acp-registry/${agent.id}/')) {
      return true;
    }
  }
  return false;
}

/// Builds a safe host install command that downloads over HTTPS-only,
/// checksum-verifies (when [AcpRegistryBinaryTarget.sha256] is present),
/// extracts into a fresh private staging directory, validates archive members
/// and path containment, atomically swaps into the target version directory,
/// and prints the resolved absolute executable path for [target].
///
/// Generates a PowerShell script when [platformKey] identifies a Windows
/// target (`windows-*`) and a POSIX subshell script otherwise. Throws a
/// [FormatException] when the agent ID, version, archive URL, checksum, `cmd`
/// path, or archive extension fails validation.
String buildAcpRegistryBinaryInstallCommand({
  required AcpRegistryAgent agent,
  required AcpRegistryBinaryTarget target,
  String? platformKey,
}) {
  final safeId = validateAcpRegistryId(agent.id);
  final safeVersion = validateAcpRegistryVersion(agent.version);
  final archiveUrl = validateAcpRegistryHttpsUrl(
    target.archive,
    fieldName: 'archive',
  );
  final safeCmd = validateAcpRegistryBinaryCmd(target.cmd);
  final expectedSha256 = validateAcpRegistrySha256(target.sha256);

  if (platformKey != null && isWindowsAcpRegistryPlatformKey(platformKey)) {
    return _buildWindowsPowerShellBinaryInstallCommand(
      safeId: safeId,
      safeVersion: safeVersion,
      archiveUrl: archiveUrl,
      safeCmd: safeCmd,
      expectedSha256: expectedSha256,
    );
  }

  final archivePath = Uri.parse(archiveUrl).path.toLowerCase();
  final bool isTarGz;
  if (archivePath.endsWith('.tar.gz') || archivePath.endsWith('.tgz')) {
    isTarGz = true;
  } else if (archivePath.endsWith('.zip')) {
    isTarGz = false;
  } else {
    throw const FormatException(
      'Unsupported archive format. Only .tar.gz, .tgz, and .zip archives '
      'are supported.',
    );
  }

  final quotedId = _posixSingleQuote(safeId);
  final quotedVersion = _posixSingleQuote(safeVersion);
  final quotedArchive = _posixSingleQuote(archiveUrl);
  final quotedCmd = _posixSingleQuote(safeCmd);

  final buffer = StringBuffer()
    ..writeln('(')
    ..writeln('set -eu')
    ..writeln('parent="\$HOME/$acpRegistryBinaryInstallRoot/"$quotedId')
    ..writeln('dest="\$parent"/$quotedVersion')
    ..writeln(r'mkdir -p "$parent"')
    ..writeln(r'tmp="$(mktemp "${TMPDIR:-/tmp}/monkeyssh-acp.XXXXXX")"')
    ..writeln(r'stage="$(mktemp -d "$parent/.stage.XXXXXX")"')
    ..writeln(r'chmod 700 "$stage"')
    ..writeln(r'''trap 'rm -f "$tmp"; rm -rf "$stage"' EXIT INT TERM''')
    ..writeln(
      "curl --proto '=https' --proto-redir '=https' -fsSL -o \"\$tmp\" "
      '$quotedArchive',
    );

  if (expectedSha256 != null) {
    final quotedSha256 = _posixSingleQuote(expectedSha256);
    buffer
      ..writeln('expected=$quotedSha256')
      ..writeln('if command -v sha256sum >/dev/null 2>&1; then')
      ..writeln(
        r'''  actual="$(sha256sum "$tmp" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')"''',
      )
      ..writeln('elif command -v shasum >/dev/null 2>&1; then')
      ..writeln(
        r'''  actual="$(shasum -a 256 "$tmp" | awk '{print $1}' | tr '[:upper:]' '[:lower:]')"''',
      )
      ..writeln('else')
      ..writeln(
        "  echo 'SHA-256 verification tool (sha256sum or shasum) not found.' "
        '>&2',
      )
      ..writeln('  exit 1')
      ..writeln('fi')
      ..writeln(r'if [ "$actual" != "$expected" ]; then')
      ..writeln("  echo 'Archive SHA-256 checksum mismatch.' >&2")
      ..writeln('  exit 1')
      ..writeln('fi');
  }

  if (isTarGz) {
    buffer
      ..writeln(
        r'''if tar -tzf "$tmp" | grep -Eq '(^/|^\.\./|/\.\./|/\.\.$)'; then''',
      )
      ..writeln("  echo 'Archive contains unsafe member path.' >&2")
      ..writeln('  exit 1')
      ..writeln('fi')
      ..writeln(r'tar -xzf "$tmp" -C "$stage"');
  } else {
    buffer
      ..writeln(r'if unzip -Z1 "$tmp" >/dev/null 2>&1; then')
      ..writeln(
        r'''  if unzip -Z1 "$tmp" | grep -Eq '(^/|^\.\./|/\.\./|/\.\.$)'; then''',
      )
      ..writeln("    echo 'Archive contains unsafe member path.' >&2")
      ..writeln('    exit 1')
      ..writeln('  fi')
      ..writeln('fi')
      ..writeln(r'unzip -oq "$tmp" -d "$stage"');
  }

  buffer
    ..writeln(r'stage_real="$(cd "$stage" && pwd -P)"')
    ..writeln('cmd_rel=$quotedCmd')
    ..writeln(r'cmd_path="$stage_real/$cmd_rel"')
    ..writeln(r'if [ ! -f "$cmd_path" ] || [ -L "$cmd_path" ]; then')
    ..writeln(
      "  echo 'Expected agent executable was not found after extraction.' >&2",
    )
    ..writeln('  exit 1')
    ..writeln('fi')
    ..writeln(r'cmd_dir="$(cd "$(dirname "$cmd_path")" && pwd -P)"')
    ..writeln(r'case "$cmd_dir" in')
    ..writeln(r'  "$stage_real"|"$stage_real"/*) ;;')
    ..writeln('  *)')
    ..writeln("    echo 'Extracted executable escapes install directory.' >&2")
    ..writeln('    exit 1')
    ..writeln('    ;;')
    ..writeln('esac')
    ..writeln(r'stage_resolved="$cmd_dir/$(basename "$cmd_path")"')
    ..writeln(r'if [ -L "$stage_resolved" ]; then')
    ..writeln("  echo 'Extracted executable must not be a symlink.' >&2")
    ..writeln('  exit 1')
    ..writeln('fi')
    ..writeln(r'chmod +x "$stage_resolved"')
    ..writeln(r'if [ -e "$dest" ]; then')
    ..writeln(r'  backup="$(mktemp -d "$parent/.old.XXXXXX")"')
    ..writeln(r'  chmod 700 "$backup"')
    ..writeln(r'  mv "$dest" "$backup/prev"')
    ..writeln(r'  if ! mv "$stage" "$dest"; then')
    ..writeln(r'    mv "$backup/prev" "$dest" || true')
    ..writeln(r'    rm -rf "$backup"')
    ..writeln('    exit 1')
    ..writeln('  fi')
    ..writeln(r'  rm -rf "$backup"')
    ..writeln('else')
    ..writeln(r'  mv "$stage" "$dest"')
    ..writeln('fi')
    ..writeln(r'dest_real="$(cd "$dest" && pwd -P)"')
    ..writeln(r'resolved="$dest_real/$cmd_rel"')
    ..writeln(r'''printf '%s\n' "$resolved"''')
    ..write(')');

  return buffer.toString();
}

String _buildWindowsPowerShellBinaryInstallCommand({
  required String safeId,
  required String safeVersion,
  required String archiveUrl,
  required String safeCmd,
  required String? expectedSha256,
}) {
  final archivePath = Uri.parse(archiveUrl).path.toLowerCase();
  if (!archivePath.endsWith('.zip')) {
    throw const FormatException(
      'Unsupported Windows archive format. Only .zip archives are supported.',
    );
  }
  final quotedId = _powershellSingleQuote(safeId);
  final quotedVersion = _powershellSingleQuote(safeVersion);
  final quotedArchive = _powershellSingleQuote(archiveUrl);
  final windowsCmd = safeCmd.replaceAll('/', r'\');
  final quotedCmd = _powershellSingleQuote(windowsCmd);

  final buffer = StringBuffer()
    ..writeln('& {')
    ..writeln(r"$ErrorActionPreference = 'Stop'")
    ..writeln(
      '[Net.ServicePointManager]::SecurityProtocol = '
      '[Net.SecurityProtocolType]::Tls12',
    )
    ..writeln(
      r'$parent = Join-Path $env:LOCALAPPDATA '
      "(Join-Path 'monkeyssh\\acp-registry' $quotedId)",
    )
    ..writeln(r'$dest = Join-Path $parent ' + quotedVersion)
    ..writeln(r'New-Item -ItemType Directory -Path $parent -Force | Out-Null')
    ..writeln(
      r'$tmp = Join-Path ([System.IO.Path]::GetTempPath()) '
      "('monkeyssh-acp-' + [Guid]::NewGuid().ToString('N') + '.zip')",
    )
    ..writeln(
      r"$stage = Join-Path $parent ('.stage-' + [Guid]::NewGuid().ToString('N'))",
    )
    ..writeln(r'$backup = $null')
    ..writeln('try {')
    ..writeln(r'  New-Item -ItemType Directory -Path $stage -Force | Out-Null')
    ..writeln(
      '  \$response = Invoke-WebRequest -UseBasicParsing -Uri $quotedArchive '
      r'-OutFile $tmp -PassThru',
    )
    ..writeln(
      r'  if ($response.BaseResponse -and $response.BaseResponse.ResponseUri '
      r"-and $response.BaseResponse.ResponseUri.Scheme -ne 'https') {",
    )
    ..writeln("    throw 'Archive download redirected to a non-HTTPS URL.'")
    ..writeln('  }');

  if (expectedSha256 != null) {
    final quotedSha256 = _powershellSingleQuote(expectedSha256);
    buffer
      ..writeln('  \$expected = $quotedSha256')
      ..writeln(
        r'  $actual = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash.ToLowerInvariant()',
      )
      ..writeln(r'  if ($actual -ne $expected) {')
      ..writeln("    throw 'Archive SHA-256 checksum mismatch.'")
      ..writeln('  }');
  }

  buffer
    ..writeln('  Add-Type -AssemblyName System.IO.Compression.FileSystem')
    ..writeln(r'  $zip = [System.IO.Compression.ZipFile]::OpenRead($tmp)')
    ..writeln('  try {')
    ..writeln(r'    foreach ($entry in $zip.Entries) {')
    ..writeln(r"      $entryPath = $entry.FullName -replace '\\', '/'")
    ..writeln(
      r"      if ($entryPath.StartsWith('/') -or $entryPath -match '^[A-Za-z]:' "
      r"-or $entryPath -match '(^|/)\.\.(/|$)') {",
    )
    ..writeln("        throw 'Archive contains unsafe member path.'")
    ..writeln('      }')
    ..writeln('    }')
    ..writeln(r'  } finally { $zip.Dispose() }')
    ..writeln(
      r'  Expand-Archive -LiteralPath $tmp -DestinationPath $stage -Force',
    )
    ..writeln(r'  $stageFull = [System.IO.Path]::GetFullPath($stage)')
    ..writeln('  \$cmdRel = $quotedCmd')
    ..writeln(
      r'  $cmdPath = [System.IO.Path]::GetFullPath((Join-Path $stageFull $cmdRel))',
    )
    ..writeln(
      r'  if (-not $cmdPath.StartsWith($stageFull + '
      '[System.IO.Path]::DirectorySeparatorChar, '
      '[System.StringComparison]::OrdinalIgnoreCase)) {',
    )
    ..writeln("    throw 'Extracted executable escapes install directory.'")
    ..writeln('  }')
    ..writeln(r'  if (-not (Test-Path -LiteralPath $cmdPath -PathType Leaf)) {')
    ..writeln(
      "    throw 'Expected agent executable was not found after extraction.'",
    )
    ..writeln('  }')
    ..writeln(
      r'  if ((Get-Item -LiteralPath $cmdPath).Attributes -band '
      '[System.IO.FileAttributes]::ReparsePoint) {',
    )
    ..writeln("    throw 'Extracted executable must not be a symlink.'")
    ..writeln('  }')
    ..writeln(r'  if (Test-Path -LiteralPath $dest) {')
    ..writeln(
      r"    $backup = Join-Path $parent ('.old-' + [Guid]::NewGuid().ToString('N'))",
    )
    ..writeln(r'    Move-Item -LiteralPath $dest -Destination $backup')
    ..writeln('  }')
    ..writeln('  try {')
    ..writeln(r'    Move-Item -LiteralPath $stage -Destination $dest')
    ..writeln('  } catch {')
    ..writeln(
      r'    if ($backup -and (Test-Path -LiteralPath $backup)) { '
      r'Move-Item -LiteralPath $backup -Destination $dest }',
    )
    ..writeln('    throw')
    ..writeln('  }')
    ..writeln(
      r'  if ($backup -and (Test-Path -LiteralPath $backup)) { '
      r'Remove-Item -LiteralPath $backup -Recurse -Force }',
    )
    ..writeln(
      r'  $resolved = Join-Path ([System.IO.Path]::GetFullPath($dest)) $cmdRel',
    )
    ..writeln(r'  Write-Output $resolved')
    ..writeln('} finally {')
    ..writeln(
      r'  Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue',
    )
    ..writeln(
      r'  if (Test-Path -LiteralPath $stage) { '
      r'Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }',
    )
    ..writeln('}')
    ..write('}');

  return buffer.toString();
}

String _posixSingleQuote(String value) => "'${value.replaceAll("'", r"'\''")}'";

String _powershellSingleQuote(String value) =>
    "'${value.replaceAll("'", "''")}'";

Map<String, Object?> _expectJsonObject(Object? json, String label) {
  if (json is! Map || json.keys.any((key) => key is! String)) {
    throw FormatException('$label must be a JSON object.');
  }
  return Map<String, Object?>.from(json);
}

String _expectSafeNonEmptyString(Object? value, {required String fieldName}) {
  if (value is! String) {
    throw FormatException('$fieldName must be a string.');
  }
  final trimmed = value.trim();
  if (trimmed.isEmpty) {
    throw FormatException('$fieldName must not be blank.');
  }
  if (_unsafeTextPattern.hasMatch(trimmed) ||
      _invisibleTextPattern.hasMatch(trimmed)) {
    throw FormatException(
      '$fieldName must not contain control or invisible characters.',
    );
  }
  return trimmed;
}

String _parseOptionalDisplayString(Object? value, {required String fieldName}) {
  if (value == null) return '';
  if (value is! String) {
    throw FormatException('$fieldName must be a string.');
  }
  final normalized = value.replaceAll(RegExp(r'[\r\n\t]+'), ' ').trim();
  if (_unsafeTextPattern.hasMatch(normalized) ||
      _invisibleTextPattern.hasMatch(normalized)) {
    throw FormatException(
      '$fieldName must not contain control or invisible characters.',
    );
  }
  return normalized;
}

String? _parseOptionalHttpsUrl(Object? value, {required String fieldName}) {
  if (value == null) return null;
  if (value is! String) {
    throw FormatException('$fieldName must be a string.');
  }
  return validateAcpRegistryHttpsUrl(value, fieldName: fieldName);
}

List<String> _parseStringList(
  Object? value, {
  required String fieldName,
  bool allowEmptyItems = true,
}) {
  if (value == null) return const <String>[];
  if (value is! List<Object?>) {
    throw FormatException('$fieldName must be a list of strings.');
  }
  final result = <String>[];
  for (final item in value) {
    if (item is! String) {
      throw FormatException('$fieldName entries must be strings.');
    }
    if (_unsafeTextPattern.hasMatch(item) ||
        _invisibleTextPattern.hasMatch(item)) {
      throw FormatException(
        '$fieldName entries must not contain control or invisible characters.',
      );
    }
    if (!allowEmptyItems && item.trim().isEmpty) {
      continue;
    }
    result.add(allowEmptyItems ? item : item.trim());
  }
  return List<String>.unmodifiable(result);
}

Map<String, String> _parseEnvMap(Object? value, {required String fieldName}) {
  if (value == null) return const <String, String>{};
  final map = _expectJsonObject(value, fieldName);
  final result = <String, String>{};
  for (final entry in map.entries) {
    final key = entry.key.trim();
    validateAcpEnvironmentVariableNames([key]);
    final envValue = entry.value;
    if (envValue is! String) {
      throw FormatException('$fieldName values must be strings.');
    }
    if (_unsafeTextPattern.hasMatch(envValue) ||
        _invisibleTextPattern.hasMatch(envValue)) {
      throw FormatException(
        '$fieldName values must not contain control or invisible characters.',
      );
    }
    result[key] = envValue;
  }
  return Map<String, String>.unmodifiable(result);
}
