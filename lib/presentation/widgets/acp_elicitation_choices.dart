import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import 'acp_chat_typography.dart';

/// Whether this platform usually has a hardware keyboard, so option rows show
/// their number-key shortcut.
bool acpShowsKeyShortcuts(BuildContext context) =>
    switch (Theme.of(context).platform) {
      TargetPlatform.macOS ||
      TargetPlatform.windows ||
      TargetPlatform.linux => true,
      _ => false,
    };

/// One answer an agent offers: a full-width row with a radio or checkbox
/// mark, the option's title, and its description.
///
/// Rows grow with their text; nothing an option says is truncated.
class AcpChoiceTile extends StatefulWidget {
  /// Creates an option row.
  const AcpChoiceTile({
    required this.label,
    required this.selected,
    required this.onTap,
    this.description,
    this.multiple = false,
    this.shortcut,
    this.compact = false,
    super.key,
  });

  /// The option's title.
  final String label;

  /// Optional explanation under [label].
  final String? description;

  /// Whether the option is picked.
  final bool selected;

  /// Whether several options can be picked (checkbox) or one (radio).
  final bool multiple;

  /// Picks or clears the option; `null` disables the row.
  final VoidCallback? onTap;

  /// Number key that picks the option, shown on desktop platforms.
  final int? shortcut;

  /// A shorter row, as wide as its label, for side-by-side choices such
  /// as Yes and No.
  final bool compact;

  @override
  State<AcpChoiceTile> createState() => _AcpChoiceTileState();
}

class _AcpChoiceTileState extends State<AcpChoiceTile> {
  var _focused = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final selected = widget.selected;
    final enabled = widget.onTap != null;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final border = _focused
        ? BorderSide(color: scheme.onSurface, width: 2)
        : selected
        ? BorderSide(color: scheme.primary, width: 1.5)
        : BorderSide(color: scheme.outlineVariant);
    final fill = selected
        ? Color.alphaBlend(
            scheme.primary.withValues(alpha: 0.12),
            scheme.surfaceContainerHigh,
          )
        : scheme.surfaceContainerHigh;
    final description = widget.description;
    final labelStyle = theme.textTheme.bodyLarge?.copyWith(
      fontWeight: FontWeight.w600,
      color: enabled ? scheme.onSurface : scheme.onSurfaceVariant,
      height: 1.3,
    );
    final shortcut = widget.shortcut;
    return Semantics(
      container: true,
      inMutuallyExclusiveGroup: !widget.multiple,
      checked: selected,
      enabled: enabled,
      label: widget.label,
      hint: description,
      onTap: widget.onTap,
      excludeSemantics: true,
      child: AnimatedContainer(
        duration: reduceMotion
            ? Duration.zero
            : const Duration(milliseconds: 120),
        curve: Curves.easeOutCubic,
        constraints: BoxConstraints(minHeight: widget.compact ? 48 : 56),
        decoration: ShapeDecoration(
          color: fill,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
            side: border,
          ),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            excludeFromSemantics: true,
            borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
            onTap: widget.onTap == null
                ? null
                : () {
                    HapticFeedback.selectionClick();
                    widget.onTap!();
                  },
            onFocusChange: (focused) => setState(() => _focused = focused),
            focusColor: Colors.transparent,
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: widget.compact ? 12 : 14,
                vertical: widget.compact ? 10 : 13,
              ),
              child: Row(
                mainAxisSize: widget.compact
                    ? MainAxisSize.min
                    : MainAxisSize.max,
                crossAxisAlignment: widget.compact
                    ? CrossAxisAlignment.center
                    : CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: EdgeInsets.only(top: widget.compact ? 0 : 1),
                    child: AcpChoiceMark(
                      selected: selected,
                      multiple: widget.multiple,
                      enabled: enabled,
                    ),
                  ),
                  SizedBox(width: widget.compact ? 8 : 12),
                  Flexible(
                    fit: widget.compact ? FlexFit.loose : FlexFit.tight,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(widget.label, style: labelStyle),
                        if (description != null && !widget.compact) ...[
                          const SizedBox(height: 3),
                          Text(
                            description,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: scheme.onSurfaceVariant,
                              height: 1.4,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (shortcut != null && acpShowsKeyShortcuts(context))
                    Padding(
                      padding: const EdgeInsets.only(left: 8, top: 2),
                      child: Text(
                        '$shortcut',
                        style: FluttyTheme.monoStyle.copyWith(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The radio circle or checkbox square of an option row.
class AcpChoiceMark extends StatelessWidget {
  /// Creates a mark.
  const AcpChoiceMark({
    required this.selected,
    required this.multiple,
    this.enabled = true,
    super.key,
  });

  /// Whether the option is picked.
  final bool selected;

  /// Checkbox (square) rather than radio (circle).
  final bool multiple;

  /// Whether the row can be used.
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final radius = multiple
        ? BorderRadius.circular(5)
        : BorderRadius.circular(10);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return AnimatedContainer(
      duration: reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 120),
      width: 20,
      height: 20,
      decoration: BoxDecoration(
        color: selected ? scheme.primary : Colors.transparent,
        borderRadius: radius,
        border: selected
            ? null
            : Border.all(
                color: enabled ? scheme.onSurfaceVariant : scheme.outline,
                width: 1.5,
              ),
      ),
      child: selected
          ? Icon(Icons.check_rounded, size: 15, color: scheme.onPrimary)
          : null,
    );
  }
}

/// A few short options side by side in equal widths when every label fits
/// on one line, and as full-width rows when one does not.
class AcpChoiceSegments extends StatelessWidget {
  /// Creates the group.
  const AcpChoiceSegments({
    required this.labels,
    required this.selected,
    required this.onTap,
    this.multiple = false,
    this.shortcuts = false,
    super.key,
  });

  /// Option titles.
  final List<String> labels;

  /// Whether each option is picked.
  final List<bool> selected;

  /// Called with the tapped option's index; `null` disables the group.
  final ValueChanged<int>? onTap;

  /// Checkboxes rather than radios.
  final bool multiple;

  /// Whether to show number-key shortcuts.
  final bool shortcuts;

  /// Horizontal space a compact tile spends outside its label: padding,
  /// mark, gap, and a little slack for the border.
  static const _tileChrome = 12 * 2 + 20 + 8 + 4;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.bodyLarge
        ?.copyWith(fontWeight: FontWeight.w600);
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    double widest() {
      var widest = 0.0;
      for (final label in labels) {
        final painter = TextPainter(
          text: TextSpan(text: label, style: style),
          textDirection: direction,
          textScaler: scaler,
          maxLines: 1,
        )..layout();
        if (painter.width > widest) widest = painter.width;
        painter.dispose();
      }
      return widest;
    }

    Widget tile(int index, {required bool compact}) => AcpChoiceTile(
      label: labels[index],
      compact: compact,
      multiple: multiple,
      selected: selected[index],
      shortcut: shortcuts && index < 9 ? index + 1 : null,
      onTap: onTap == null ? null : () => onTap!(index),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        const gap = FluttyTheme.spacingSm;
        final share =
            (constraints.maxWidth - gap * (labels.length - 1)) / labels.length;
        if (widest() + _tileChrome <= share) {
          return Row(
            children: [
              for (var index = 0; index < labels.length; index++) ...[
                if (index > 0) const SizedBox(width: gap),
                Expanded(child: tile(index, compact: true)),
              ],
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var index = 0; index < labels.length; index++) ...[
              if (index > 0) const SizedBox(height: gap),
              tile(index, compact: false),
            ],
          ],
        );
      },
    );
  }
}

/// Yes and No side by side, like a two-option question, so a question can
/// show that it has not been answered yet.
class AcpYesNoChoice extends StatelessWidget {
  /// Creates the pair.
  const AcpYesNoChoice({
    required this.value,
    required this.onChanged,
    this.shortcuts = false,
    super.key,
  });

  /// The current answer, `null` while unanswered.
  final bool? value;

  /// Called with the tapped answer; `null` disables both.
  final ValueChanged<bool>? onChanged;

  /// Whether to show the 1 and 2 key shortcuts.
  final bool shortcuts;

  @override
  Widget build(BuildContext context) => AcpChoiceSegments(
    labels: const ['Yes', 'No'],
    selected: [value ?? false, value == false],
    shortcuts: shortcuts,
    onTap: onChanged == null ? null : (index) => onChanged!(index == 0),
  );
}

/// The agent's preview of an option: plain monospace text behind a toggle,
/// scrolled sideways rather than wrapped so code keeps its shape.
class AcpChoicePreview extends StatefulWidget {
  /// Creates a preview toggle.
  const AcpChoicePreview({
    required this.optionLabel,
    required this.preview,
    super.key,
  });

  /// The option the preview belongs to, for screen readers.
  final String optionLabel;

  /// The preview text.
  final String preview;

  @override
  State<AcpChoicePreview> createState() => _AcpChoicePreviewState();
}

class _AcpChoicePreviewState extends State<AcpChoicePreview> {
  var _open = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(left: 32, top: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            label: _open
                ? 'Hide preview of ${widget.optionLabel}'
                : 'Show preview of ${widget.optionLabel}',
            excludeSemantics: true,
            button: true,
            onTap: () => setState(() => _open = !_open),
            child: TextButton.icon(
              style: TextButton.styleFrom(
                foregroundColor: scheme.onSurfaceVariant,
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              onPressed: () => setState(() => _open = !_open),
              icon: Icon(_open ? Icons.expand_less : Icons.code, size: 16),
              label: Text(_open ? 'Hide preview' : 'Preview'),
            ),
          ),
          if (_open)
            Container(
              width: double.infinity,
              constraints: const BoxConstraints(maxHeight: 240),
              margin: const EdgeInsets.only(top: 2, bottom: 4),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(12),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: SelectableText(
                    widget.preview,
                    style: AcpChatTypography.monoStyleOf(context).copyWith(
                      fontSize: 12,
                      height: 1.45,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// A free-text answer box with the sheet's field styling. While focused it
/// reminds the user that the text goes to the agent as plain text.
class AcpAnswerTextField extends StatefulWidget {
  /// Creates an answer box.
  const AcpAnswerTextField({
    required this.controller,
    required this.agentLabel,
    this.hintText,
    this.errorText,
    this.keyboardType = TextInputType.text,
    this.monospace = false,
    this.autocorrect = true,
    this.maxLines = 1,
    this.inputFormatters,
    this.suffixIcon,
    this.prefixIcon,
    this.autofocus = false,
    this.enabled = true,
    this.focusNode,
    super.key,
  });

  /// Holds the text.
  final TextEditingController controller;

  /// The agent the text goes to.
  final String agentLabel;

  /// Placeholder.
  final String? hintText;

  /// Error shown under the box.
  final String? errorText;

  /// Keyboard to show.
  final TextInputType keyboardType;

  /// Whether to use the monospace style (numbers, emails, addresses).
  final bool monospace;

  /// Whether to autocorrect and suggest words.
  final bool autocorrect;

  /// Most lines before the box scrolls; more than one allows line breaks.
  final int maxLines;

  /// Input restrictions.
  final List<TextInputFormatter>? inputFormatters;

  /// Trailing control, such as a date picker.
  final Widget? suffixIcon;

  /// Leading icon.
  final Widget? prefixIcon;

  /// Whether to focus as soon as it appears.
  final bool autofocus;

  /// Whether the box accepts input.
  final bool enabled;

  /// Optional focus node.
  final FocusNode? focusNode;

  @override
  State<AcpAnswerTextField> createState() => _AcpAnswerTextFieldState();
}

class _AcpAnswerTextFieldState extends State<AcpAnswerTextField> {
  FocusNode? _ownFocus;
  FocusNode get _focus => widget.focusNode ?? (_ownFocus ??= FocusNode());
  var _focused = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocus);
  }

  @override
  void didUpdateWidget(AcpAnswerTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      (oldWidget.focusNode ?? _ownFocus)?.removeListener(_onFocus);
      _focus.addListener(_onFocus);
    }
  }

  void _onFocus() {
    if (_focused != _focus.hasFocus) setState(() => _focused = _focus.hasFocus);
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocus);
    _ownFocus?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final multiline = widget.maxLines > 1;
    return TextField(
      controller: widget.controller,
      focusNode: _focus,
      enabled: widget.enabled,
      autofocus: widget.autofocus,
      keyboardType: multiline ? TextInputType.multiline : widget.keyboardType,
      textInputAction: multiline
          ? TextInputAction.newline
          : TextInputAction.done,
      minLines: 1,
      maxLines: widget.maxLines,
      autocorrect: widget.autocorrect,
      enableSuggestions: widget.autocorrect,
      textCapitalization: widget.autocorrect
          ? TextCapitalization.sentences
          : TextCapitalization.none,
      style: widget.monospace ? FluttyTheme.monoStyle : null,
      inputFormatters: widget.inputFormatters,
      onTapOutside: (_) => _focus.unfocus(),
      decoration: InputDecoration(
        hintText: widget.hintText,
        errorText: widget.errorText,
        errorMaxLines: 3,
        helperText: _focused && widget.errorText == null
            ? 'Sent to ${widget.agentLabel} as plain text. Don’t include '
                  'passwords, API keys, or tokens.'
            : null,
        helperMaxLines: 2,
        suffixIcon: widget.suffixIcon,
        prefixIcon: widget.prefixIcon,
      ),
    );
  }
}
