import 'package:material_ui/material_ui.dart';

/// Short pickers keep the standard menu and bottom sheet layouts.
const int kAcpLongChoiceList = 48;

/// Builds just the visible part of a long agent choice list.
///
/// Keep the selected radio mounted so tabbing into the group can find it.
/// Once focus enters the list, let the framework traverse the complete
/// set of controls, including arrow-key wrapping at either end.
class AcpChoiceList extends StatefulWidget {
  /// Creates a scrolling list of choices and their section headings.
  const AcpChoiceList({
    required this.rows,
    this.selectedRadio,
    this.toggleFocus,
    super.key,
  });

  /// The rows in display order.
  final List<Widget> rows;

  /// The value Tab should focus in a settings picker, if one is selected.
  final String? selectedRadio;

  /// An already focused toggle may move here without a new focus event.
  final FocusNode? toggleFocus;

  /// When a keyboard user changes the list, keep the button visible even if
  /// the new choices move it far down the list. A tap leaves focus alone.
  static FocusNode? focusForToggle(GlobalKey? key) {
    final target = FocusManager.instance.primaryFocus;
    if (key == null || target == null) return null;
    var focused = false;
    target.context?.visitAncestorElements((element) {
      focused = element.widget.key == key;
      return !focused;
    });
    if (!focused) return null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (target.hasPrimaryFocus) {
        target.context?.findRenderObject()?.showOnScreen();
      }
    });
    return target;
  }

  @override
  State<AcpChoiceList> createState() => _AcpChoiceListState();
}

class _AcpChoiceListState extends State<AcpChoiceList> {
  // The viewport doubles the cache extent and subtracts one side again.
  // Keep that arithmetic finite when we need every row for traversal.
  static const _allRows = ScrollCacheExtent.pixels(double.maxFinite / 2);
  late bool _hasFocus = widget.toggleFocus?.hasPrimaryFocus ?? false;

  void _onFocusChange(bool focused) {
    setState(() => _hasFocus = focused);
    if (!focused || widget.selectedRadio == null) return;

    // Tab may have scrolled to an estimate of the selected radio's position.
    // Reveal it again once the rows above it have their actual heights.
    final target = FocusManager.instance.primaryFocus;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && target != null && target.hasPrimaryFocus) {
        target.context?.findRenderObject()?.showOnScreen();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final rows = widget.rows;
    final selected = widget.selectedRadio == null
        ? -1
        : rows.indexWhere(
            (row) =>
                row is RadioListTile<String> &&
                row.value == widget.selectedRadio,
          );
    var count = 0;
    final indices = [
      for (final row in rows)
        if (row is Divider) null else count++,
    ];
    Widget section(int start, int end) => SliverList(
      delegate: SliverChildBuilderDelegate(
        (_, index) => rows[start + index],
        childCount: end - start,
        semanticIndexCallback: (_, index) => indices[start + index],
      ),
    );
    return Focus(
      canRequestFocus: false,
      onFocusChange: _onFocusChange,
      child: CustomScrollView(
        primary: false,
        shrinkWrap: true,
        semanticChildCount: count,
        scrollCacheExtent:
            _hasFocus || MediaQuery.accessibleNavigationOf(context)
            ? _allRows
            : null,
        slivers: [
          if (selected < 0)
            section(0, rows.length)
          else ...[
            if (selected > 0) section(0, selected),
            SliverToBoxAdapter(
              child: IndexedSemantics(
                index: indices[selected]!,
                child: rows[selected],
              ),
            ),
            if (selected + 1 < rows.length) section(selected + 1, rows.length),
          ],
        ],
      ),
    );
  }
}
