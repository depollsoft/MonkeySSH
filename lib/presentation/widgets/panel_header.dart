import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import 'mono_header_title.dart';

/// The views a panel offers, in order, and the one on screen.
typedef PanelViews = ({
  List<String> names,
  int selected,
  ValueChanged<int> onSelected,
});

/// A consistent header bar for a top-level panel (Hosts, Connections, Keys,
/// Snippets). Enlarged labels and narrow split panes can wrap the tools
/// below the title without moving any actions offscreen.
class PanelHeader extends StatelessWidget {
  /// Creates a panel header.
  const PanelHeader({
    required this.title,
    this.actions = const [],
    this.views,
    super.key,
  });

  /// The panel title, e.g. `hosts`.
  final String title;

  /// Trailing, right-aligned action widgets (e.g. buttons).
  final List<Widget> actions;

  /// Other ways to view the panel, shown in place of [title].
  final PanelViews? views;

  /// Minimum height shared by the panel headers.
  static const double height = 56;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final fourTools = views != null && actions.length >= 4;
    return Container(
      constraints: const BoxConstraints(minHeight: height),
      padding: EdgeInsetsDirectional.fromSTEB(18, 4, fourTools ? 4 : 10, 4),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: colorScheme.outlineVariant)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final views = this.views;
          final heading = views == null
              ? Semantics(
                  header: true,
                  child: MonoHeaderTitle(title, fontSize: 23),
                )
              : _PanelViewSwitch(views, gap: fourTools ? 8 : 14);
          final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
          // The MonkeyMux navigator can have four actions, including a
          // text button. Wrap them before they truncate the panel title.
          final inlineWidth = views != null
              ? (fourTools ? 368 : 330)
              : (actions.length >= 4 ? 320 : 235);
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

/// Panel titles side by side. The current one carries the cursor. Both use the
/// 20px default so they share a phone's width with the panel's actions. Enlarged
/// titles that don't fit take a line each.
class _PanelViewSwitch extends StatelessWidget {
  const _PanelViewSwitch(this.views, {required this.gap});

  final double gap;

  final PanelViews views;

  @override
  Widget build(BuildContext context) => Wrap(
    children: [
      for (final (index, name) in views.names.indexed)
        Semantics(
          header: index == views.selected,
          button: true,
          selected: index == views.selected,
          child: InkWell(
            onTap: index == views.selected
                ? null
                : () => views.onSelected(index),
            borderRadius: BorderRadius.circular(8),
            child: Container(
              constraints: const BoxConstraints(minHeight: 48),
              padding: EdgeInsetsDirectional.only(
                end: index == views.names.length - 1 ? 0 : gap,
              ),
              child: Align(
                widthFactor: 1,
                alignment: AlignmentDirectional.centerStart,
                child: index == views.selected
                    ? MonoHeaderTitle(name)
                    : Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: FluttyTheme.displayMono(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
              ),
            ),
          ),
        ),
    ],
  );
}
