// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/presentation/widgets/acp_native_starting_view.dart';
import 'package:monkeyssh/presentation/widgets/agent_tool_icon.dart';
import 'package:monkeyssh/presentation/widgets/cursor_block.dart';

void registerAcpNativeStartingViewTests() {
  group('acp_native_starting_view', () {
    testWidgets('shows branded live startup state and phase', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: AcpNativeStartingView(
              providerLabel: 'Cursor Agent',
              detail: 'checking native adapter…',
              resuming: false,
              tool: AgentLaunchTool.cursorAgent,
            ),
          ),
        ),
      );

      expect(find.text('starting Cursor Agent'), findsOneWidget);
      expect(find.text('checking native adapter…'), findsOneWidget);
      expect(find.byType(CursorBlock), findsOneWidget);
      expect(
        tester.widget<AgentToolIcon>(find.byType(AgentToolIcon)).tool,
        AgentLaunchTool.cursorAgent,
      );
      expect(
        tester
            .getSemantics(
              find.byKey(const ValueKey<String>('native-agent-starting')),
            )
            .label,
        startsWith('starting Cursor Agent. checking native adapter…'),
      );
    });

    testWidgets('updates to resume phase without overflowing a narrow phone', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(240, 480);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: AcpNativeStartingView(
              providerLabel: 'Claude Agent',
              detail: 'opening persistent agent session…',
              resuming: true,
              tool: AgentLaunchTool.claudeCode,
            ),
          ),
        ),
      );

      expect(find.text('resuming Claude Agent'), findsOneWidget);
      expect(find.text('opening persistent agent session…'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'centers within horizontal safe area insets without double-insetting',
      (tester) async {
        const size = Size(466, 678);
        tester.view
          ..physicalSize = size
          ..devicePixelRatio = 1
          ..padding = const FakeViewPadding(left: 16, right: 84, bottom: 34)
          ..viewPadding = const FakeViewPadding(
            left: 16,
            right: 84,
            bottom: 34,
          );
        addTearDown(tester.view.reset);

        const view = AcpNativeStartingView(
          providerLabel: 'Antigravity',
          detail: 'checking native adapter…',
          resuming: false,
          tool: AgentLaunchTool.antigravity,
        );

        await tester.pumpWidget(const MaterialApp(home: Scaffold(body: view)));

        final starting = find.byKey(
          const ValueKey<String>('native-agent-starting'),
        );
        final bareRect = tester.getRect(starting);
        final bareIconCenterX = tester
            .getRect(find.byType(AgentToolIcon))
            .center
            .dx;
        expect(bareRect.left, 16);
        expect(bareRect.right, size.width - 84);
        expect(bareIconCenterX, (16 + size.width - 84) / 2);

        // Inside an existing horizontal SafeArea (as in AgentChatScreen), the
        // alignment matches without applying the inset a second time.
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: SafeArea(top: false, bottom: false, child: view),
            ),
          ),
        );

        final wrappedRect = tester.getRect(starting);
        final wrappedIconCenterX = tester
            .getRect(find.byType(AgentToolIcon))
            .center
            .dx;
        expect(wrappedRect.left, bareRect.left);
        expect(wrappedRect.right, bareRect.right);
        expect(wrappedIconCenterX, bareIconCenterX);
      },
    );
  });
}
