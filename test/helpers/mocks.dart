// Shared one-line mocktail doubles. Register fallback values per test file.

import 'package:cross_file/cross_file.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/port_forward_repository.dart';
import 'package:monkeyssh/data/repositories/snippet_repository.dart';
import 'package:monkeyssh/domain/services/agent_launch_preset_service.dart';
import 'package:monkeyssh/domain/services/agent_management_service.dart';
import 'package:monkeyssh/domain/services/agent_session_discovery_service.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/domain/services/secure_transfer_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';

class MockSshClient extends Mock implements SSHClient {}

/// Mock dartssh2 [SSHSession] (an exec or shell channel), not the app's
/// [SshSession]; see [MockSshSession] for that.
class MockSSHSession extends Mock implements SSHSession {}

class MockSshSession extends Mock implements SshSession {}

class MockSshService extends Mock implements SshService {}

class MockSftpClient extends Mock implements SftpClient {}

class MockSftpFile extends Mock implements SftpFile {}

class MockHostRepository extends Mock implements HostRepository {}

class MockPortForwardRepository extends Mock implements PortForwardRepository {}

class MockSnippetRepository extends Mock implements SnippetRepository {}

class MockAuthService extends Mock implements AuthService {}

class MockMonetizationService extends Mock implements MonetizationService {}

class MockFlutterSecureStorage extends Mock implements FlutterSecureStorage {}

class MockHostCliLaunchPreferencesService extends Mock
    implements HostCliLaunchPreferencesService {}

class MockAgentLaunchPresetService extends Mock
    implements AgentLaunchPresetService {}

class MockAgentManagementService extends Mock
    implements AgentManagementService {}

class MockAgentSessionDiscoveryService extends Mock
    implements AgentSessionDiscoveryService {}

class MockMonkeyMuxService extends Mock implements MonkeyMuxService {}

class MockTmuxService extends Mock implements TmuxService {}

class MockRemoteFileService extends Mock implements RemoteFileService {}

class MockSecureTransferService extends Mock implements SecureTransferService {}

class MockXFile extends Mock implements XFile {}
