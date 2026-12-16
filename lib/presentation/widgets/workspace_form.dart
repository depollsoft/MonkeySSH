import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import 'adaptive_button_row.dart';

/// A single reading column with actions within reach above the keyboard.
/// A short window (landscape with IME, or a propped fold) needs the space
/// for the current field, so the same actions scroll with the form there.
class WorkspaceForm extends StatelessWidget {
  /// Creates a form body. The enclosing [Form] owns validation and dirty state.
  const WorkspaceForm({
    required this.children,
    required this.actions,
    this.controller,
    super.key,
  });

  /// Fields in focus order.
  final List<Widget> children;

  /// Primary action last. Long labels stack at full width.
  final List<Widget> actions;

  /// Optional handle used to reveal invalid fields.
  final ScrollController? controller;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final bar = Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: AdaptiveButtonRow(children: actions),
    );
    return SafeArea(
      top: false,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: LayoutBuilder(
            builder: (context, bounds) {
              final textHeight = MediaQuery.textScalerOf(context).scale(15);
              final pin =
                  bounds.maxHeight >
                  152 + actions.length * (34 + textHeight * 2);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      controller: controller,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 18, 16, 24),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: children,
                            ),
                          ),
                          if (!pin) bar,
                        ],
                      ),
                    ),
                  ),
                  if (pin) ...[
                    Divider(height: 1, color: scheme.outlineVariant),
                    bar,
                  ],
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// A small heading that names a related group of fields.
class FormSectionTitle extends StatelessWidget {
  /// Creates a labeled section in the reading order.
  const FormSectionTitle(this.label, {super.key});

  /// The field group.
  final String label;

  @override
  Widget build(BuildContext context) => Semantics(
    header: true,
    child: Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Text(
        label,
        style: FluttyTheme.displayMono(
          fontSize: 15,
          color: Theme.of(context).colorScheme.onSurface,
        ),
      ),
    ),
  );
}

/// Related fields share a single surface. The label remains visible inside
/// the row while typing. A focused or invalid field keeps its own underline.
class WorkspaceFieldGroup extends StatelessWidget {
  /// Creates an inset field group.
  const WorkspaceFieldGroup({required this.children, super.key});

  /// Fields, with dividers inserted between them.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final border = UnderlineInputBorder(
      borderRadius: BorderRadius.zero,
      borderSide: BorderSide(color: scheme.onPrimaryContainer, width: 2),
    );
    final error = border.copyWith(
      borderSide: BorderSide(color: scheme.error, width: 2),
    );
    return Material(
      color: scheme.surfaceContainerHighest,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
        side: BorderSide(color: scheme.outline),
      ),
      clipBehavior: Clip.antiAlias,
      child: Theme(
        data: theme.copyWith(
          inputDecorationTheme: theme.inputDecorationTheme.copyWith(
            filled: false,
            contentPadding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
            floatingLabelBehavior: FloatingLabelBehavior.always,
            floatingLabelStyle: theme.textTheme.titleMedium?.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
            enabledBorder: InputBorder.none,
            border: InputBorder.none,
            focusedBorder: border,
            errorBorder: error,
            focusedErrorBorder: error,
            errorMaxLines: 4,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (index, field) in children.indexed) ...[
              if (index > 0)
                Divider(
                  height: 1,
                  indent: 16,
                  endIndent: 16,
                  color: scheme.outline,
                ),
              field,
            ],
          ],
        ),
      ),
    );
  }
}
