import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, TextField;
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/screens/remote_text_editor_screen.dart';

import 'in_memory_sftp.dart';
import 'test_fixtures.dart';

/// Connects host 1 to [server] as connection 7, until the test ends.
///
/// `app` puts a screen in an app with that connection. Pumping it again keeps
/// the connection and the database.
({AppDatabase database, Widget Function(Widget home) app}) connectSftpHost(
  InMemorySftpClient server,
) {
  final ssh = ClosableMockSshClient();
  when(ssh.sftp).thenAnswer((_) async => server);
  final session = testSshSession(ssh, connectionId: 7, username: 'demo');
  addTearDown(session.close);
  final database = openTestDatabase();
  return (
    database: database,
    app: (home) => ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(database),
        activeSessionsProvider.overrideWith(
          () => TestActiveSessionsNotifier(sessions: [session]),
        ),
        monetizationServiceProvider.overrideWithValue(
          createMockMonetizationService(),
        ),
        monetizationStateProvider.overrideWith(
          (ref) => Stream.value(freeMonetizationState),
        ),
      ],
      child: MaterialApp(theme: FluttyTheme.dark, home: home),
    ),
  );
}

/// Unmounts the app and lets its last timers run out.
Future<void> closeSftpApp(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 1));
}

/// The text field of the open remote file editor.
final remoteEditorField = find.descendant(
  of: find.byType(RemoteTextEditorScreen),
  matching: find.byType(TextField),
);
