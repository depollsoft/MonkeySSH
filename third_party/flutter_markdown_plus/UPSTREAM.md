# Upstream source

This package is vendored from `flutter_markdown_plus` **1.0.12** on pub.dev
(foresightmobile/flutter_markdown_plus, BSD licensed; see `LICENSE`). Only
`lib/`, `pubspec.yaml`, `LICENSE`, `AUTHORS`, `README.md` and `CHANGELOG.md`
are kept; the upstream tests, example app and screenshots live in the upstream
repository. `analysis_options.yaml` is ours and only sets the formatter's page
width; with it, `dart format` changes nothing.

## Patch

Flutter 3.50 deprecates `package:flutter/material.dart` and
`package:flutter/cupertino.dart` in favour of the `material_ui` and
`cupertino_ui` packages, which MonkeySSH uses. Those packages are separate
implementations: their `Theme`, `ThemeData` and `SelectableText` are different
classes from the SDK's. Upstream 1.0.12 still imports the SDK libraries, so
inside the app it could not take the app's `ThemeData`, and its selectable
text looked up an SDK `Theme` that is not there.

The patch makes three small changes on top of upstream 1.0.12:

- `lib/src/*.dart`: `package:flutter/material.dart` becomes
  `package:material_ui/material_ui.dart`, and `package:flutter/cupertino.dart`
  becomes `package:cupertino_ui/cupertino_ui.dart`.
- `pubspec.yaml`: adds those two dependencies and drops the dev dependencies
  and screenshot entries that belong to the files not kept.
- `lib/src/builder.dart`: strips outer `MediaQuery` safe-area padding around
  embedded horizontal `Scrollbar` widgets (`pre` and `table`) so their thumbs
  stay at the block's bottom edge, and bounds `IntrinsicColumnWidth` tables to
  `max(viewportWidth, minIntrinsicWidth)` inside their horizontal scroll view
  so long cells wrap to fit before scrolling horizontally.

Replace this directory with the published package once upstream moves to
`material_ui` and includes these layout fixes.
