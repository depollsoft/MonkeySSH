// ignore_for_file: public_member_api_docs

import '../../integration_test/helpers/live_ssh_terminal_helpers_cases.dart';
import '../data/repositories/decrypt_cost_characterization_cases.dart';
import '../data/repositories/repositories_cases.dart';
import '../data/security/pbkdf2_sha256_cases.dart';
import '../domain/commands/save_host_command_cases.dart';
import '../domain/services/auth_service_cases.dart';
import '../domain/services/port_forward_browser_service_cases.dart';
import '../domain/services/ssh_identity_cache_cases.dart';
import '../main_bundled_licenses_cases.dart';
import 'native_project_configuration_cases.dart';
import 'secret_encryption_service_cases.dart';
import 'terminal_csi_cancellation_cases.dart';
import 'terminal_query_response_cases.dart';
import 'xterm_painter_cursor_cases.dart';
import 'xterm_paragraph_cache_cases.dart';

void main() {
  registerDataRepositoriesDecryptCostCharacterizationTests();
  registerDataRepositoriesRepositoriesTests();
  registerDomainCommandsSaveHostCommandTests();
  registerHelpersLiveSshTerminalHelpersTests();
  registerMainBundledLicensesTests();
  registerUnitAuthServiceTests();
  registerPbkdf2Sha256Tests();
  registerSshIdentityCacheTests();
  registerUnitDomainServicesPortForwardBrowserServiceTests();
  registerUnitNativeProjectConfigurationTests();
  registerUnitSecretEncryptionServiceTests();
  registerUnitTerminalCsiCancellationTests();
  registerUnitTerminalQueryResponseTests();
  registerUnitXtermPainterCursorTests();
  registerUnitXtermParagraphCacheTests();
}
