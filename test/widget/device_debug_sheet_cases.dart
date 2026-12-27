// ignore_for_file: public_member_api_docs

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/services/device_debug_service.dart';
import 'package:monkeyssh/presentation/widgets/device_debug_sheet.dart';

import '../helpers/tooltip_finder.dart';

class _Controller extends Mock
    with ChangeNotifier
    implements DeviceDebugSessionController {
  _Controller(this.state);

  @override
  final DeviceDebugState state;
}

void registerWidgetDeviceDebugSheetTests() {
  group('device_debug_sheet', () {
    // Everything the sheet reports has to be inside it: a snackbar on the
    // page would sit behind it.
    Finder inSheet(Finder finder) =>
        find.descendant(of: find.byType(BottomSheet), matching: finder);

    Future<void> open(
      WidgetTester tester,
      DeviceDebugSessionController controller,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showDeviceDebugSheet(
                  context: context,
                  controller: controller,
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
    }

    testWidgets('says when Developer options cannot open', (tester) async {
      final controller = _Controller(
        const DeviceDebugState(
          phase: DeviceDebugPhase.waitingForWirelessDebugging,
          message: 'Turn on Wireless debugging.',
        ),
      );
      var opens = false;
      when(controller.openDeveloperOptions).thenAnswer((_) async => opens);
      await open(tester, controller);
      final error = inSheet(find.text('Could not open Developer options.'));

      await tester.tap(find.text('Open Wireless debugging'));
      await tester.pumpAndSettle();
      expect(error, findsOneWidget);

      opens = true;
      await tester.tap(find.text('Open Wireless debugging'));
      await tester.pumpAndSettle();
      expect(error, findsNothing);
    });

    testWidgets('confirms the copied ADB serial', (tester) async {
      final clipboard = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            ..setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.setData') {
                clipboard.add((call.arguments as Map)['text'] as String);
              }
              return null;
            });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await open(
        tester,
        _Controller(
          const DeviceDebugState(
            phase: DeviceDebugPhase.active,
            message: 'Connected.',
            remoteAddress: '127.0.0.1:41002',
          ),
        ),
      );

      await tester.tap(findTooltip('Copy ADB serial'));
      await tester.pump();
      expect(clipboard, ['127.0.0.1:41002']);
      expect(inSheet(findTooltip('Copied')), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(inSheet(findTooltip('Copy ADB serial')), findsOneWidget);
    });
  });
}
