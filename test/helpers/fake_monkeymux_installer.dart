import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

/// Reports [installation] as installed on every host.
final class FakeMonkeyMuxInstaller extends MonkeyMuxInstallerService {
  /// Creates an installer that awaits [onEnsureInstalled] before it answers.
  FakeMonkeyMuxInstaller({
    this.installation = const MonkeyMuxInstallation(
      executablePath: '/helper',
      platform: 'linux-amd64',
      version: 'test',
    ),
    this.onEnsureInstalled,
  }) : super(
         manifestFuture: Future.value(
           const MonkeyMuxManifest(version: 'test', entries: []),
         ),
         remoteFileService: const RemoteFileService(),
       );

  /// The helper found on the host.
  final MonkeyMuxInstallation installation;

  /// Runs during each install.
  final Future<void> Function(SshSession session)? onEnsureInstalled;

  /// Number of installs asked for.
  int ensureCount = 0;

  /// The confirmation passed to the last install.
  MonkeyMuxInstallConfirmation? lastConfirmInstall;

  /// The priority of the last install.
  SshExecPriority? lastPriority;

  @override
  Future<MonkeyMuxInstallation> ensureInstalled(
    SshSession session, {
    SshExecPriority priority = SshExecPriority.low,
    MonkeyMuxInstallConfirmation? confirmInstall,
    MonkeyMuxInstallation? Function()? reuseInstallation,
  }) async {
    ensureCount += 1;
    lastConfirmInstall = confirmInstall;
    lastPriority = priority;
    await onEnsureInstalled?.call(session);
    return installation;
  }
}
