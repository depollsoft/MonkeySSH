import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';

/// Shows [child] in a scrolling page without animations, in the dark theme
/// unless [theme] is given.
Widget wrap(Widget child, {ThemeData? theme}) => MaterialApp(
  theme: theme ?? FluttyTheme.dark,
  home: MediaQuery(
    data: const MediaQueryData(disableAnimations: true),
    child: Scaffold(body: SingleChildScrollView(child: child)),
  ),
);
