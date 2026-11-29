/// The Flutter SDK's Material library, for the whole app to import.
///
/// Flutter 3.50 deprecates `package:flutter/material.dart` in favour of
/// `package:material_ui`, a separate and newer implementation whose widgets
/// behave differently in places (transition timing, menu focus, tooltips).
/// The app stays on the SDK's library until that move is tested on devices,
/// and imports it only through this file so the deprecation is suppressed in
/// one place and the switch is a one-line change.
library;

// ignore: deprecated_member_use
export 'package:flutter/material.dart';
