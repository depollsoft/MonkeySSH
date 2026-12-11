import 'package:material_ui/material_ui.dart';

import '../models/acp_timeline.dart';

/// Renders an in-chat model transition as a subtle italic metadata line.
class AcpModelChangeView extends StatelessWidget {
  /// Creates a model-change view.
  const AcpModelChangeView({required this.entry, super.key});

  /// The model-change entry to render.
  final AcpModelChangeEntry entry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final style = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurfaceVariant,
      fontStyle: FontStyle.italic,
      height: 4 / 3,
    );
    return Semantics(
      container: true,
      label:
          'Model changed from ${entry.previousModelLabel} to '
          '${entry.modelLabel}',
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Text(entry.displayText, style: style),
        ),
      ),
    );
  }
}
