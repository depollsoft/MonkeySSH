// ignore_for_file: public_member_api_docs

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/widgets/connection_viewer.dart';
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

  testWidgets('ConnectionPreviewViewer keeps counting what stays on screen', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final viewers = container.read(previewedConnectionsProvider);
    final counted = <Set<int>>[];
    viewers.addListener(
      () => counted.add({
        for (final id in [1, 2, 3])
          if (viewers.contains(id)) id,
      }),
    );
    Future<void> show(List<int> connectionIds) => tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: ConnectionPreviewViewer(
          connectionIds: connectionIds,
          child: const SizedBox(),
        ),
      ),
    );

    await show([1, 2]);
    expect(counted.last, {1, 2});
    counted.clear();
    await show([2, 1]);
    expect(counted, isEmpty);
    await show([2, 3]);
    expect(counted, everyElement(contains(2)));
    expect(counted.last, {2, 3});

    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const SizedBox()),
    );
    expect(counted.last, isEmpty);
  });
}
