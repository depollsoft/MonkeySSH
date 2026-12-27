# Upstream source

This package is vendored from `flutter_markdown_plus` **1.1.0** on pub.dev
(foresightmobile/flutter_markdown_plus, BSD licensed; see `LICENSE`). Only
`lib/`, `pubspec.yaml`, `LICENSE`, `AUTHORS`, `README.md` and `CHANGELOG.md`
are kept; the upstream tests, example app and screenshots live in the upstream
repository. `analysis_options.yaml` is ours and only sets the formatter's page
width; with it, `dart format` changes nothing.

## Patches

### Material imports

Flutter 3.50 deprecates `package:flutter/material.dart` and
`package:flutter/cupertino.dart` in favour of the `material_ui` and
`cupertino_ui` packages, which MonkeySSH uses. Those packages are separate
implementations: their `Theme`, `ThemeData` and `SelectableText` are different
classes from the SDK's. Upstream 1.1.0 still imports the SDK libraries, so
inside the app it could not take the app's `ThemeData`, and its selectable
text looked up an SDK `Theme` that is not there.

This patch changes no code, only where the same names come from:

- `lib/src/*.dart`: `package:flutter/material.dart` becomes
  `package:material_ui/material_ui.dart`, and `package:flutter/cupertino.dart`
  becomes `package:cupertino_ui/cupertino_ui.dart`.
- `pubspec.yaml`: adds those two dependencies and drops the dev dependencies
  and screenshot entries that belong to the files not kept.

### Scrollbars and wide tables

`lib/src/builder.dart` strips outer `MediaQuery` safe-area padding around
embedded horizontal `Scrollbar` widgets (`pre` and `table`) so their thumbs
stay at the block's bottom edge, and bounds `IntrinsicColumnWidth` tables to
`max(viewportWidth, minIntrinsicWidth)` inside their horizontal scroll view
so long cells wrap to fit before scrolling horizontally.

### Reused blocks

`MarkdownBuilder` in `lib/src/builder.dart` takes `reusesBlocks` (off by
default, and off in upstream's own widgets). A builder with it returns the same
widget again for an element that an earlier `build` was given in the same
place, so that `AcpMarkdownBody` rebuilds only the last item of a list or table
that streams in. `links` lists the link recognizers in what `build` returned.
For this, the builder no longer adds an empty text to a blank table cell or
list item of the document it was given.

### Block tags

`_kBlockTags` in `lib/src/builder.dart` is a set. Upstream's list grows with
every `build` that has a block builder.

### Alert container tag cleanup

When an unknown container element such as a GitHub alert `div` exits
`visitElementAfter` early because `_inlines.length < 2`, `lib/src/builder.dart`
still resets `_currentBlockTag` and updates `_lastVisitedTag` so following
headings and paragraphs keep their configured alignment and padding.

## Going back to upstream

Replace this directory with the published package once upstream moves to
`material_ui`, and carry the patches after the first one over unless upstream
has them.
