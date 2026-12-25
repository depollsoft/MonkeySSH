// ignore_for_file: depend_on_referenced_packages

import 'package:flutter_test/flutter_test.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

/// Records opened links instead of launching them.
class RecordingUrlLauncher extends UrlLauncherPlatform {
  /// Every link that was opened, in order.
  final opened = <String>[];

  /// The mode of the last launch.
  PreferredLaunchMode? mode;

  /// How often the app asked whether it can open a link.
  int canLaunchCalls = 0;

  /// What each launch answers.
  Future<bool> Function() launchResult = () async => true;

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async {
    canLaunchCalls++;
    return false;
  }

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) {
    mode = options.mode;
    opened.add(url);
    return launchResult();
  }
}

/// Installs a [RecordingUrlLauncher] until the test ends.
RecordingUrlLauncher installRecordingUrlLauncher() {
  final previous = UrlLauncherPlatform.instance;
  final launcher = RecordingUrlLauncher();
  UrlLauncherPlatform.instance = launcher;
  addTearDown(() => UrlLauncherPlatform.instance = previous);
  return launcher;
}
