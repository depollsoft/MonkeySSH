import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Finds [Tooltip] widgets whose message matches [message].
///
/// Use this instead of `find.byTooltip`. That finder reads the semantics
/// tooltip of the framework's `RawTooltip`, and falls back to the message
/// only for the Flutter SDK's own `Tooltip` class. The app's tooltips are
/// `package:material_ui`'s, so it misses every one built with
/// `excludeFromSemantics: true`.
Finder findTooltip(Pattern message, {bool skipOffstage = true}) =>
    find.byWidgetPredicate((widget) {
      if (widget is! Tooltip) {
        return false;
      }
      final text = widget.message ?? widget.richMessage?.toPlainText() ?? '';
      return message is RegExp ? message.hasMatch(text) : text == message;
    }, skipOffstage: skipOffstage);
