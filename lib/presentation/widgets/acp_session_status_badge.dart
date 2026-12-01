import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/services/acp_session_status_lookup.dart';
import 'acp_session_presentation.dart';

/// Short label for a session the agent holds open (unstable
/// `session/status`), in the active status tone the session lists use.
const kAcpSessionOpenLabel = 'open';

/// Screen-reader wording for [kAcpSessionOpenLabel].
const kAcpSessionOpenSemantics = 'open in the agent';

/// The "open" marker beside a session row.
class AcpSessionOpenBadge extends StatelessWidget {
  /// Creates the marker; [style] is the row's metadata style.
  const AcpSessionOpenBadge({this.style, super.key});

  /// Base text style; the active status color is applied on top.
  final TextStyle? style;

  @override
  Widget build(BuildContext context) => Text(
    kAcpSessionOpenLabel,
    key: const ValueKey('acp-session-open-badge'),
    semanticsLabel: kAcpSessionOpenSemantics,
    style: (style ?? FluttyTheme.monoStyle.copyWith(fontSize: 12)).copyWith(
      color: acpStatusColor(
        Theme.of(context).colorScheme,
        AcpStatusTone.active,
      ),
    ),
  );
}

/// A one-line [child] led by the "open" marker while [open], so the marker
/// arriving never changes the line's height.
class AcpSessionOpenPrefixed extends StatelessWidget {
  /// Creates the line; [style] is its metadata style.
  const AcpSessionOpenPrefixed({
    required this.open,
    required this.child,
    this.style,
    super.key,
  });

  /// Whether the agent holds the session open.
  final bool open;

  /// The line's own text, which should be one line.
  final Widget child;

  /// The line's text style, for the marker and its separator.
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    if (!open) return child;
    return Row(
      children: [
        AcpSessionOpenBadge(style: style),
        ExcludeSemantics(child: Text(' · ', style: style)),
        Flexible(child: child),
      ],
    );
  }
}

/// Asks [lookup] about [sessionId] while this row is built, and rebuilds
/// [builder] when the agent reports it open.
///
/// The request is made once, when the row first appears; a row disposed
/// before its turn in the queue drops its request.
class AcpSessionStatusRequest extends StatefulWidget {
  /// Creates a request scope for one row.
  const AcpSessionStatusRequest({
    required this.lookup,
    required this.sessionId,
    required this.builder,
    super.key,
  });

  /// The list's lookup, shared by its rows.
  final AcpSessionStatusLookup lookup;

  /// The row's session.
  final String sessionId;

  /// Builds the row; `open` is whether the agent holds the session open.
  final Widget Function(BuildContext context, bool open) builder;

  @override
  State<AcpSessionStatusRequest> createState() =>
      _AcpSessionStatusRequestState();
}

class _AcpSessionStatusRequestState extends State<AcpSessionStatusRequest> {
  @override
  void initState() {
    super.initState();
    widget.lookup.request(widget.sessionId);
  }

  @override
  void didUpdateWidget(AcpSessionStatusRequest oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.lookup, widget.lookup) ||
        oldWidget.sessionId != widget.sessionId) {
      oldWidget.lookup.release(oldWidget.sessionId);
      widget.lookup.request(widget.sessionId);
    }
  }

  @override
  void dispose() {
    widget.lookup.release(widget.sessionId);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.lookup,
    builder: (context, _) =>
        widget.builder(context, widget.lookup.isOpen(widget.sessionId)),
  );
}
