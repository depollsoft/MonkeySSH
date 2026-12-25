// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';

import '../test/helpers/test_fixtures.dart';
import 'helpers/live_ssh_terminal_helpers.dart';
import 'helpers/tmux_bar_helpers.dart';

const _tmuxWorkingDirectory = String.fromEnvironment('FLUTTY_TMUX_BAR_WORKDIR');
const _expectedProviders = <String>[
  'Claude Code',
  'Codex',
  'Copilot CLI',
  'OpenCode',
];

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() predicate, {
  required String description,
  String Function()? debugState,
  Duration timeout = const Duration(seconds: 30),
  Duration step = const Duration(milliseconds: 200),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump(step);
    if (predicate()) {
      return;
    }
  }

  final details = debugState?.call();
  fail(
    details == null || details.isEmpty
        ? 'Timed out waiting for $description'
        : 'Timed out waiting for $description\n$details',
  );
}

String _describeVisibleAiSessionState(WidgetTester tester) {
  final providerTiles = _expectedProviders
      .map((provider) {
        final titleFinder = find.text(provider);
        if (titleFinder.evaluate().isEmpty) {
          return '$provider=<missing>';
        }
        final tileFinder = find.ancestor(
          of: titleFinder.first,
          matching: find.byType(ListTile),
        );
        if (tileFinder.evaluate().isEmpty) {
          return '$provider=<no tile>';
        }
        final tileTexts = find
            .descendant(of: tileFinder.first, matching: find.byType(Text))
            .evaluate()
            .map((element) => (element.widget as Text).data?.trim())
            .whereType<String>()
            .where((text) => text.isNotEmpty)
            .toList(growable: false);
        return '$provider=${tileTexts.join(' / ')}';
      })
      .join(' || ');
  final visibleTexts =
      tester.allWidgets
          .whereType<Text>()
          .map((widget) => widget.data?.trim())
          .whereType<String>()
          .where((text) => text.isNotEmpty)
          .toSet()
          .toList()
        ..sort();
  return 'Provider tiles: $providerTiles\n'
      'Visible text widgets: ${visibleTexts.join(' | ')}';
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final binding = IntegrationTestWidgetsFlutterBinding.instance;

  testWidgets(
    'shows recent AI sessions for every expected provider on device',
    (tester) async {
      expect(_tmuxWorkingDirectory, isNotEmpty);

      final handleBar = await openTmuxBarHost(
        tester,
        label: 'Local tmux AI sessions',
        workingDirectory: _tmuxWorkingDirectory,
        overrides: [
          monetizationStateProvider.overrideWith(
            (ref) => Stream.value(proMonetizationState),
          ),
        ],
      );

      await tester.tap(handleBar);
      await tester.pumpAndSettle(const Duration(seconds: 2));

      await pumpUntilFound(
        tester,
        find.text('AI Sessions'),
        timeout: const Duration(seconds: 15),
      );
      await tester.tap(find.text('AI Sessions'));
      await tester.pump();

      try {
        await _pumpUntil(
          tester,
          () =>
              _expectedProviders.every(
                (provider) => find.text(provider).evaluate().isNotEmpty,
              ) &&
              find
                  .text('No recent sessions for this project')
                  .evaluate()
                  .isEmpty &&
              find.text('No recent sessions found').evaluate().isEmpty &&
              find
                  .text('Could not load recent AI sessions.')
                  .evaluate()
                  .isEmpty,
          description:
              'all expected AI session providers with non-empty results',
          debugState: () => _describeVisibleAiSessionState(tester),
          timeout: const Duration(seconds: 90),
        );
      } on TestFailure {
        await binding.takeScreenshot('tmux-ai-sessions-timeout');
        rethrow;
      }

      for (final provider in _expectedProviders) {
        expect(find.text(provider), findsWidgets);
      }
      expect(find.text('No recent sessions for this project'), findsNothing);
      expect(find.text('No recent sessions found'), findsNothing);
      expect(find.text('Could not load recent AI sessions.'), findsNothing);

      await binding.takeScreenshot('tmux-ai-sessions-populated');
    },
  );
}
