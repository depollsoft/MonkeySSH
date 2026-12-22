// ignore_for_file: public_member_api_docs

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/widgets/window_title_viewer.dart';

void registerWidgetWindowTitleViewerTests() {
  testWidgets('WindowTitleViewer counts only while its list shows', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final viewers = container.read(windowTitleViewersProvider);
    Future<void> show({
      int connectionId = 1,
      bool visible = true,
      bool covered = false,
    }) => tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: TickerMode(
          enabled: !covered,
          child: WindowTitleViewer(
            connectionId: connectionId,
            visible: visible,
            child: const SizedBox(),
          ),
        ),
      ),
    );

    await show();
    expect(viewers.contains(1), isTrue);
    await show(covered: true);
    expect(viewers.contains(1), isFalse);
    await show();
    expect(viewers.contains(1), isTrue);
    await show(visible: false);
    expect(viewers.contains(1), isFalse);
    await show(connectionId: 2);
    expect(viewers.contains(1), isFalse);
    expect(viewers.contains(2), isTrue);

    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const SizedBox()),
    );
    expect(viewers.contains(2), isFalse);
  });
}
