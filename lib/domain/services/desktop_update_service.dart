import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../models/app_distribution.dart';
import 'settings_service.dart';
import 'user_engagement.dart';

/// Only the GitHub desktop distribution ships a verifier next to the app.
bool get supportsDesktopUpdates =>
    const bool.fromEnvironment('MONKEYSSH_DESKTOP_UPDATES') &&
    !kIsWeb &&
    (isDirectMac ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux);

/// The native helper never sends a path, command or arbitrary message.
enum DesktopUpdateStatus {
  /// No check has completed in this process.
  idle,

  /// Looking for and verifying a stable release.
  checking,

  /// Already on the latest release.
  current,

  /// Inno Setup will run once all windows close.
  windows,

  /// The notarized direct Mac build waits for this app to quit.
  macos,

  /// A verified Debian package is waiting for local authorization.
  debian,

  /// Waiting for the system package manager.
  installing,

  /// The next launch will use the updated application.
  updated,

  /// A network, verification or installation error.
  failed,
}

/// A pending Debian install keeps the private download in the helper process.
typedef DesktopUpdateResult = ({
  DesktopUpdateStatus status,
  String version,
  Future<void> Function()? install,
});

Future<DesktopUpdateResult> _checkRelease() async {
  final directory = p.dirname(Platform.resolvedExecutable);
  final executable = Platform.isMacOS
      ? p.join(p.dirname(directory), 'Helpers', 'monkeyssh-update')
      : p.join(
          directory,
          Platform.isWindows ? 'monkeyssh-update.exe' : 'monkeyssh-update',
        );
  final process = await Process.start(
    executable,
    const [],
    // Detached processes on macOS may be reparented to launchd.
    environment: Platform.isMacOS ? {'MONKEYSSH_APP_PID': '$pid'} : null,
    mode: Platform.isWindows || Platform.isMacOS
        ? ProcessStartMode.detachedWithStdio
        : ProcessStartMode.normal,
  );
  unawaited(process.stderr.drain<void>().catchError((Object _) {}));
  final lines = StreamIterator(
    process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
  );
  Future<String> nextLine() async {
    if (!await lines.moveNext().timeout(const Duration(minutes: 6))) {
      throw const FormatException('No update result');
    }
    return lines.current;
  }

  var pending = false;
  try {
    final line = await nextLine();
    final match = RegExp(
      r'^(current|windows|macos|debian|updated) ([0-9]+\.[0-9]+\.[0-9]+)$',
    ).firstMatch(line);
    if (match == null) throw const FormatException('Update failed');
    final status = DesktopUpdateStatus.values.byName(match[1]!);
    final version = match[2]!;
    pending = status == DesktopUpdateStatus.debian;
    return (
      status: status,
      version: version,
      install: !pending
          ? null
          : () async {
              try {
                process.stdin.writeln('install');
                await process.stdin.flush();
                if (await nextLine() != 'updated $version') {
                  throw const FormatException('Install failed');
                }
              } finally {
                await lines.cancel();
                await process.stdin.close();
              }
            },
    );
  } finally {
    if (!pending) {
      await lines.cancel();
      await process.stdin.close();
    }
  }
}

/// One app-wide update check at a time. No SSH session or app restart is
/// required, and update failures never prevent the app from starting.
class DesktopUpdateService extends ChangeNotifier {
  /// Creates the controller. The runner can be substituted in tests.
  DesktopUpdateService(
    this._settings, {
    Future<DesktopUpdateResult> Function() checkRelease = _checkRelease,
    DateTime Function() now = DateTime.now,
  }) : _check = checkRelease,
       _now = now;

  final SettingsService _settings;
  final Future<DesktopUpdateResult> Function() _check;
  final DateTime Function() _now;
  Future<void> Function()? _install;
  bool _disposed = false;
  bool _busy = false;

  /// Null until the device preference has been read.
  bool? automatic;

  /// The latest check or install result.
  DesktopUpdateStatus status = DesktopUpdateStatus.idle;

  /// The signed target version, when one was found.
  String? version;

  /// Text shared by Settings and the non-blocking home notification.
  String get message => switch (status) {
    DesktopUpdateStatus.idle => 'Check GitHub and apply any available update.',
    DesktopUpdateStatus.checking =>
      'Checking for updates and verifying downloads…',
    DesktopUpdateStatus.current => 'MonkeySSH is up to date.',
    DesktopUpdateStatus.windows =>
      'MonkeySSH $version will install when all windows close.',
    DesktopUpdateStatus.macos =>
      'MonkeySSH Direct $version will install when you quit the app.',
    DesktopUpdateStatus.debian =>
      'MonkeySSH $version is ready. Linux will ask for authorization.',
    DesktopUpdateStatus.installing => 'Installing MonkeySSH $version…',
    DesktopUpdateStatus.updated =>
      'MonkeySSH $version is installed. Reopen the app when you’re ready.',
    DesktopUpdateStatus.failed => 'Couldn’t complete the update. Try again or download from GitHub Releases.',
  };

  /// Change the device-local preference for future checks.
  Future<void> setAutomatic(bool value) async {
    await _settings.setBool(SettingKeys.desktopAutoUpdate, value: value);
    if (_disposed) return;
    automatic = value;
    notifyListeners();
    if (value) unawaited(check());
  }

  /// Automatic checks are daily across launches. Manual checks bypass the
  /// throttle and work even when automatic checks have been switched off.
  Future<void> check({bool manual = false}) async {
    if (_disposed ||
        _busy ||
        status == DesktopUpdateStatus.windows ||
        status == DesktopUpdateStatus.macos ||
        status == DesktopUpdateStatus.updated ||
        _install != null) {
      return;
    }
    _busy = true;
    try {
      automatic ??= await _settings.getBool(
        SettingKeys.desktopAutoUpdate,
        defaultValue: true,
      );
      if (_disposed) return;
      final last = await _settings.getInt(SettingKeys.desktopLastUpdateCheck);
      if (_disposed) return;
      final now = _now().millisecondsSinceEpoch;
      if (!manual &&
          (automatic != true ||
              last != null &&
                  now >= last &&
                  now - last < const Duration(days: 1).inMilliseconds)) {
        return;
      }
      status = DesktopUpdateStatus.checking;
      notifyListeners();
      final result = await _check();
      if (_disposed) return;
      status = result.status;
      version = result.version;
      _install = result.install;
      // A pending update may need to be retried on the next launch.
      if (status == DesktopUpdateStatus.current) {
        await _settings.setInt(SettingKeys.desktopLastUpdateCheck, now);
      }
    } on Object {
      status = DesktopUpdateStatus.failed;
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// Only a user action can start the system authorization prompt.
  Future<void> installDebian() async {
    final install = _install;
    if (_disposed || _busy || install == null) return;
    _busy = true;
    _install = null;
    status = DesktopUpdateStatus.installing;
    notifyListeners();
    try {
      await install();
      status = DesktopUpdateStatus.updated;
    } on Object {
      status = DesktopUpdateStatus.failed;
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// The engagement timer pauses off screen and catches up on return.
final desktopUpdateServiceProvider = Provider<DesktopUpdateService>((ref) {
  final service = DesktopUpdateService(ref.watch(settingsServiceProvider));
  final timer = EngagementTimer(
    interval: const Duration(hours: 1),
    onTick: () => unawaited(service.check()),
  );
  ref
    ..onDispose(timer.cancel)
    ..onDispose(service.dispose);
  unawaited(service.check());
  return service;
});
