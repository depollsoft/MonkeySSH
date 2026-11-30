import 'package:material_ui/material_ui.dart';

import '../../domain/models/acp_recent_session.dart';
import 'terminal_overlay_focus.dart';

/// Asks for a new name for a native chat session, prefilled with
/// [currentTitle].
///
/// Completes with the trimmed name, or `null` when the user cancels or keeps
/// the current name.
Future<String?> showAcpRenameSessionDialog(
  BuildContext context, {
  String? currentTitle,
}) => showDialog<String>(
  context: context,
  requestFocus: terminalOverlayRouteRequestFocus(context),
  builder: (context) =>
      AcpRenameSessionDialog(currentTitle: currentTitle?.trim() ?? ''),
);

/// The rename dialog's content; see [showAcpRenameSessionDialog].
class AcpRenameSessionDialog extends StatefulWidget {
  /// Creates the dialog.
  const AcpRenameSessionDialog({required this.currentTitle, super.key});

  /// The session's title now, or empty when it has none.
  final String currentTitle;

  @override
  State<AcpRenameSessionDialog> createState() => _AcpRenameSessionDialogState();
}

class _AcpRenameSessionDialogState extends State<AcpRenameSessionDialog> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.currentTitle)
        ..selection = TextSelection(
          baseOffset: 0,
          extentOffset: widget.currentTitle.length,
        );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _controller.text.trim();
    if (name.isEmpty) return;
    Navigator.pop(context, name == widget.currentTitle ? null : name);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Rename session'),
    content: TextField(
      key: const ValueKey('acp-rename-session-field'),
      controller: _controller,
      autofocus: true,
      maxLength: kAcpRecentTitleMaxCharacters,
      textInputAction: TextInputAction.done,
      textCapitalization: TextCapitalization.sentences,
      decoration: const InputDecoration(
        labelText: 'Name',
        hintText: 'What this session is about',
        counterText: '',
      ),
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      ValueListenableBuilder<TextEditingValue>(
        valueListenable: _controller,
        builder: (context, value, _) => FilledButton(
          onPressed: value.text.trim().isEmpty ? null : _submit,
          child: const Text('Rename'),
        ),
      ),
    ],
  );
}
