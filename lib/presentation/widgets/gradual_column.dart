import 'dart:async';

import 'package:flutter/widgets.dart';

/// How far a [GradualColumn] is. Whoever shows the column keeps this, so that
/// a column built again never goes back to fewer children: the reader could be
/// at one that is then missing.
class GradualColumnProgress {
  // More than any column has.
  static const _all = 1 << 30;

  int _allowed = GradualColumn.firstChildren;
  bool _isComplete = false;
  final _laidOut = Completer<void>();

  /// Whether the column has built all of its children. From then on it builds
  /// any others it gets at once as well.
  bool get isComplete => _isComplete;

  /// Has all missing children built in the next frame. Completes when they
  /// are laid out, or on [dispose].
  Future<void> showAll() {
    // An unfinished column builds again in the next frame anyway.
    _allowed = _all;
    return _laidOut.future;
  }

  /// Ends every wait for children that will not come any more.
  void dispose() => _endWait();

  void _builds(int length) {
    if (_isComplete || length > _allowed) {
      return;
    }
    _isComplete = true;
    _allowed = _all;
    WidgetsBinding.instance.addPostFrameCallback((_) => _endWait());
  }

  void _endWait() {
    if (!_laidOut.isCompleted) {
      _laidOut.complete();
    }
  }
}

/// A [Column] that does not hold up the app when it has very many children.
///
/// Its first frame builds [firstChildren], enough for most screens, and every
/// later one [childrenPerFrame] more until all are there.
class GradualColumn extends StatefulWidget {
  /// Creates the column.
  const GradualColumn({
    required this.progress,
    required this.children,
    this.crossAxisAlignment = CrossAxisAlignment.center,
    super.key,
  });

  /// Children in the first frame.
  static const firstChildren = 32;

  /// Children that each later frame adds. A selection area sorts all of its
  /// text again for every group, so that many small groups take clearly
  /// longer in all.
  static const childrenPerFrame = 64;

  /// How far the column is.
  final GradualColumnProgress progress;

  /// All children, also those that are not built yet.
  final List<Widget> children;

  /// How the children are placed across the column.
  final CrossAxisAlignment crossAxisAlignment;

  @override
  State<GradualColumn> createState() => _GradualColumnState();
}

class _GradualColumnState extends State<GradualColumn> {
  bool _waitsForFrame = false;

  void _addChildrenNextFrame() {
    if (_waitsForFrame) {
      return;
    }
    _waitsForFrame = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _waitsForFrame = false;
      if (mounted) {
        setState(
          () => widget.progress._allowed += GradualColumn.childrenPerFrame,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final children = widget.children;
    final progress = widget.progress.._builds(children.length);
    if (!progress.isComplete) {
      _addChildrenNextFrame();
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: widget.crossAxisAlignment,
      children: progress.isComplete
          ? children
          : children.sublist(0, progress._allowed),
    );
  }
}
