import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'panel_header.dart';

/// An action which can move between a panel's toolbar and its overflow.
typedef LibraryAction = ({String label, IconData icon, VoidCallback run});

/// A searchable Home collection. Filtering and reordering are mutually
/// exclusive, so a drag can never move a hidden search result.
class LibraryPanel extends StatefulWidget {
  /// Creates a panel. The vertical system bar can own [add] instead.
  const LibraryPanel({
    required this.title,
    required this.count,
    required this.builder,
    this.add,
    this.secondary,
    this.canArrange = false,
    this.views,
    this.viewAction,
    super.key,
  });

  /// Lowercase panel title.
  final String title;

  /// Total items before filtering.
  final int count;

  /// Creation action, when shown in the panel.
  final LibraryAction? add;

  /// Optional action such as importing hosts or creating a folder.
  final LibraryAction? secondary;

  /// Whether the collection supports manual ordering.
  final bool canArrange;

  /// Ways to view the collection, shown in place of [title].
  final PanelViews? views;

  /// Optional toggle for the selected view, next to the search action.
  final Widget? viewAction;

  /// Builds the list with a normalized query and the active editing mode.
  final Widget Function(String query, bool arranging) builder;

  @override
  State<LibraryPanel> createState() => _LibraryPanelState();
}

class _LibraryPanelState extends State<LibraryPanel> {
  String? _query;
  bool _arranging = false;

  void _finish() => setState(() {
    _query = null;
    _arranging = false;
  });

  @override
  Widget build(BuildContext context) {
    final searching = _query != null;
    final editing = searching || _arranging;
    return PopScope(
      canPop: !editing,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && editing) _finish();
      },
      child: CallbackShortcuts(
        bindings: {
          if (editing)
            const SingleActivator(LogicalKeyboardKey.escape): _finish,
        },
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (searching)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                child: TextField(
                  autofocus: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  textInputAction: TextInputAction.search,
                  onChanged: (text) =>
                      setState(() => _query = text.trim().toLowerCase()),
                  decoration: InputDecoration(
                    hintText: 'Search ${widget.title}',
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: IconButton(
                      tooltip: 'Close search',
                      icon: const Icon(Icons.close),
                      onPressed: _finish,
                    ),
                  ),
                ),
              )
            else
              LayoutBuilder(builder: _header),
            Expanded(
              child: Padding(
                // Home deliberately ignores stale insets from terminal routes.
                padding: EdgeInsets.only(
                  bottom: searching
                      ? MediaQuery.viewInsetsOf(context).bottom
                      : 0,
                ),
                child: widget.builder(_query ?? '', _arranging),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _header(BuildContext context, BoxConstraints bounds) {
    if (_arranging) {
      return PanelHeader(
        title: widget.title,
        actions: [
          TextButton.icon(
            onPressed: _finish,
            icon: const Icon(Icons.check),
            label: const Text('Done'),
          ),
        ],
      );
    }
    final width =
        (bounds.maxWidth - (widget.viewAction == null ? 0 : 48)) *
        14 /
        MediaQuery.textScalerOf(context).scale(14);
    // A second title takes the room of the labels on narrow panels.
    final views = widget.views;
    final compact = width < (views == null ? 600 : 660);
    final addLabelWidth = views != null
        ? 440
        : widget.title == 'snippets'
        ? 390
        : 350;
    final actions = <LibraryAction>[
      ?widget.secondary,
      if (widget.canArrange && widget.count > 1)
        (
          icon: Icons.swap_vert_rounded,
          label: 'Arrange',
          run: () => setState(() => _arranging = true),
        ),
    ];
    return PanelHeader(
      title: widget.title,
      views: views,
      actions: [
        ?widget.viewAction,
        if (widget.count > 0)
          IconButton(
            tooltip: 'Search ${widget.title}',
            icon: const Icon(Icons.search, size: 22),
            onPressed: () => setState(() => _query = ''),
          ),
        if (compact && actions.length > 1)
          PopupMenuButton<LibraryAction>(
            tooltip: 'More ${widget.title} actions',
            icon: const Icon(Icons.more_horiz),
            onSelected: (action) => action.run(),
            itemBuilder: (_) => [
              for (final action in actions)
                PopupMenuItem(
                  value: action,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(action.icon, size: 20),
                      const SizedBox(width: 12),
                      Flexible(child: Text(action.label)),
                    ],
                  ),
                ),
            ],
          )
        else
          for (final action in actions)
            if (compact)
              IconButton(
                tooltip: action.label,
                icon: Icon(action.icon, size: 21),
                onPressed: action.run,
              )
            else
              TextButton.icon(
                style: TextButton.styleFrom(
                  foregroundColor: Theme.of(context)
                      .colorScheme
                      .onSurfaceVariant,
                ),
                icon: Icon(action.icon, size: 18),
                label: Text(action.label),
                onPressed: action.run,
              ),
        if (widget.add case final add?)
          if (width < addLabelWidth)
            IconButton.filled(
              tooltip: add.label,
              icon: Icon(
                add.icon,
                color: Theme.of(context).colorScheme.onPrimary,
              ),
              onPressed: add.run,
            )
          else ...[
            const SizedBox(width: 6),
            FilledButton.icon(
              onPressed: add.run,
              icon: Icon(add.icon, size: 18),
              label: Text(add.label),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
              ),
            ),
          ],
      ],
    );
  }
}

/// Empty result with a way back through the search field, never the
/// collection's first-run call to action.
class LibraryNoResults extends StatelessWidget {
  /// Creates the empty result for [title].
  const LibraryNoResults(this.title, {super.key});

  /// Plural collection name.
  final String title;

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(24),
    children: [
      Text(
        'No matching $title',
        style: Theme.of(context).textTheme.titleMedium,
      ),
      const SizedBox(height: 6),
      const Text('Try a different search or close the filter.'),
    ],
  );
}
