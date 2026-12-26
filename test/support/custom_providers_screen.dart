import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/services/acp_provider_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/screens/acp_custom_providers_screen.dart';

import '../helpers/view_size.dart';

/// Pumps [home] over the settings in [db] and returns the service behind it.
Future<AcpCustomProviderService> pumpCustomProvidersScreen(
  WidgetTester tester,
  AppDatabase db, {
  Widget home = const AcpCustomProvidersScreen(),
  List<Override> overrides = const [],
}) async {
  useViewSize(tester, const Size(430, 932));
  final settings = SettingsService(db);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        settingsServiceProvider.overrideWithValue(settings),
        ...overrides,
      ],
      // The empty state's cursor blinks forever unless motion is reduced.
      child: MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: child!,
        ),
        home: home,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return AcpCustomProviderService(settings);
}

/// A clipboard for one test, which holds [text].
class FakeClipboard {
  /// Answers the platform's clipboard calls until the test ends.
  FakeClipboard() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          ..setMockMethodCallHandler(SystemChannels.platform, (call) async {
            switch (call.method) {
              case 'Clipboard.setData':
                text = (call.arguments as Map)['text'] as String?;
              case 'Clipboard.getData':
                return {'text': text};
            }
            return null;
          });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
  }

  /// What was copied last.
  String? text;
}
