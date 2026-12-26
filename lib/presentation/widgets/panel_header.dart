import 'package:material_ui/material_ui.dart';

import 'mono_header_title.dart';

/// A consistent header bar for a top-level panel (Hosts, Connections, Keys,
/// Snippets). Enlarged labels and narrow split panes can wrap the tools
/// below the title without moving any actions offscreen.
class PanelHeader extends StatelessWidget {
  /// Creates a panel header.
  const PanelHeader({required this.title, this.actions = const [], super.key});

  /// The panel title, e.g. `hosts`.
  final String title;

  /// Trailing, right-aligned action widgets (e.g. buttons).
  final List<Widget> actions;

  /// Minimum height shared by the panel headers.
  static const double height = 56;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      constraints: const BoxConstraints(minHeight: height),
      padding: const EdgeInsetsDirectional.fromSTEB(18, 4, 10, 4),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: colorScheme.outlineVariant)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final heading = Semantics(
            header: true,
            child: MonoHeaderTitle(title, fontSize: 23),
          );
          final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
          // The MonkeyMux navigator can have four actions, including a
          // text button. Wrap them before they truncate the panel title.
          final inlineWidth = actions.length >= 4 ? 320 : 235;
          if (actions.isNotEmpty &&
              constraints.maxWidth < inlineWidth * scale) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                heading,
                Wrap(
                  alignment: WrapAlignment.end,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: actions,
                ),
              ],
            );
          }
          return Row(
            children: [
              Expanded(child: heading),
              ...actions,
            ],
          );
        },
      ),
    );
  }
}
