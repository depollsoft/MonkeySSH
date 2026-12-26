import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';

/// Saves a light and a dark picture of every scene as
/// `<prefix>-<scene>-<theme>.png`, drawn with the app's own fonts.
///
/// `scripts/widget_shots.py` runs this on two versions of the code. It copies
/// this file into the older one, so keep it independent of other test helpers.
void takeWidgetShots(
  Map<String, Widget Function()> scenes, {
  required String prefix,
  required Size size,
  required bool fillScreen,
}) {
  setUpAll(_loadFonts);

  for (final scene in scenes.entries) {
    for (final (name, theme) in [
      ('light', FluttyTheme.light),
      ('dark', FluttyTheme.dark),
    ]) {
      testWidgets('${scene.key} $name', (tester) async {
        const ratio = 2.0;
        tester.view
          ..physicalSize = size * ratio
          ..devicePixelRatio = ratio;
        addTearDown(tester.view.reset);
        final dispatcher = tester.binding.platformDispatcher
          ..platformBrightnessTestValue = theme.brightness;
        addTearDown(dispatcher.clearPlatformBrightnessTestValue);
        final shadows = debugDisableShadows;
        addTearDown(() => debugDisableShadows = shadows);
        debugDisableShadows = false;
        final boundary = GlobalKey();
        final child = scene.value();
        await tester.pumpWidget(
          RepaintBoundary(
            key: boundary,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: theme,
              home: fillScreen ? child : Scaffold(body: Center(child: child)),
            ),
          ),
        );
        // Lets entry animations end without waiting for ones that never do.
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(() async {
          final render = boundary.currentContext!.findRenderObject()!;
          final image = await (render as RenderRepaintBoundary).toImage(
            pixelRatio: ratio,
          );
          final png = await image.toByteData(format: ui.ImageByteFormat.png);
          image.dispose();
          await File('$prefix-${scene.key}-$name.png')
              .writeAsBytes(png!.buffer.asUint8List());
        });
        await tester.pumpWidget(const SizedBox());
        debugDisableShadows = shadows;
      });
    }
  }
}

/// Flutter's test font draws every letter as a box.
Future<void> _loadFonts() async {
  final manifest = jsonDecode(
    await rootBundle.loadString('FontManifest.json'),
  ) as List<dynamic>;
  for (final family in manifest.cast<Map<String, dynamic>>()) {
    final loader = FontLoader(family['family'] as String);
    final fonts = family['fonts'] as List<dynamic>;
    for (final font in fonts.cast<Map<String, dynamic>>()) {
      loader.addFont(rootBundle.load(font['asset'] as String));
    }
    await loader.load();
  }
}
