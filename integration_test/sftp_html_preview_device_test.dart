import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/presentation/screens/remote_html_preview.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../test/helpers/in_memory_sftp.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a large saved page loads images and runs gallery controls', (
    tester,
  ) async {
    const path = '/C:/site/index.html';
    final sftp = InMemorySftpClient();
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final page = Uint8List(18197054);
    final start = ascii.encode(
      '<!doctype html><style>.cover{background:url(data:image/png;base64,',
    );
    final end = ascii.encode('''
)}</style>
<img src="data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGP4z8DwH4QZYAwAR8oH+WdZbrcAAAAASUVORK5CYII=">
<button onclick="document.title = 'Next slide'">Next</button>
<script>
  window.onload = () => {
    if (document.images[0].naturalWidth == 2) document.title = "Gallery ready";
  };
</script>''');
    page
      ..setAll(0, start)
      ..fillRange(start.length, page.length - end.length, 65)
      ..setAll(page.length - end.length, end);
    sftp.files[path] = page;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [databaseProvider.overrideWithValue(db)],
        child: MaterialApp(
          home: RemoteHtmlPreview(
            sftp: sftp,
            remotePath: path,
            edit: (_) async => false,
          ),
        ),
      ),
    );

    final view = find.byType(WebViewWidget);
    for (var i = 0; i < 100 && view.evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final controller = tester
        .widget<WebViewWidget>(view)
        .platform
        .params
        .controller;
    Future<void> expectTitle(String title) async {
      for (var i = 0; i < 300; i++) {
        if (await controller.getTitle() == title) return;
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(await controller.getTitle(), title);
    }

    await expectTitle('Gallery ready');
    await controller.runJavaScript('document.querySelector("button").click()');
    await expectTitle('Next slide');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
