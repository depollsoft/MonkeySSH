// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'helpers/live_ssh_terminal_helpers.dart';
import 'helpers/tmux_bar_helpers.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final binding = IntegrationTestWidgetsFlutterBinding.instance;

  testWidgets('expands the tmux bar on device', (tester) async {
    final handleBar = await openTmuxBarHost(
      tester,
      label: 'Local tmux validation',
    );

    await binding.takeScreenshot('tmux-bar-collapsed');

    await tester.tap(handleBar);
    await tester.pumpAndSettle(const Duration(seconds: 2));

    await pumpUntilFound(
      tester,
      find.text('New Window'),
      timeout: const Duration(seconds: 15),
    );
    await tester.pumpAndSettle(const Duration(seconds: 1));

    expect(find.text('New Window'), findsOneWidget);
    await binding.takeScreenshot('tmux-bar-expanded');
  });
}
