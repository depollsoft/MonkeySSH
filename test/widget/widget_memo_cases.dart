// ignore_for_file: public_member_api_docs

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/widgets/widget_memo.dart';

void registerWidgetMemoTests() {
  testWidgets('WidgetMemo builds its subtree only for new inputs', (
    tester,
  ) async {
    final memo = WidgetMemo();
    var builds = 0;
    Widget show(String text) => Directionality(
      textDirection: TextDirection.ltr,
      child: memo(
        (text, text.length),
        () => Builder(
          builder: (_) {
            builds++;
            return Text(text);
          },
        ),
      ),
    );

    await tester.pumpWidget(show('one'));
    await tester.pumpWidget(show('one'));
    expect(builds, 1);
    await tester.pumpWidget(show('two'));
    expect(builds, 2);
    expect(find.text('two'), findsOneWidget);
  });
}
