import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// An outlined button that copies [text] and says so on itself for two
/// seconds.
///
/// For bottom sheets, which cover the snackbar the page would show.
class CopyButton extends StatefulWidget {
  /// Creates a button that copies [text].
  const CopyButton({
    required this.text,
    required this.label,
    this.icon = Icons.copy,
    this.confirm,
    super.key,
  });

  /// What to put on the clipboard.
  final String text;

  /// Label while nothing was just copied.
  final String label;

  /// Icon beside [label].
  final IconData icon;

  /// Asks the user before copying; nothing is copied when it returns false.
  final Future<bool> Function()? confirm;

  @override
  State<CopyButton> createState() => _CopyButtonState();
}

class _CopyButtonState extends State<CopyButton> {
  bool _copied = false;
  Timer? _reset;

  @override
  void dispose() {
    _reset?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    if (widget.confirm case final confirm?) {
      if (!await confirm() || !mounted) return;
    }
    await Clipboard.setData(ClipboardData(text: widget.text));
    if (!mounted) return;
    setState(() => _copied = true);
    _reset?.cancel();
    _reset = Timer(
      const Duration(seconds: 2),
      () => setState(() => _copied = false),
    );
  }

  @override
  Widget build(BuildContext context) => OutlinedButton.icon(
    onPressed: _copy,
    icon: Icon(_copied ? Icons.check : widget.icon),
    label: Text(_copied ? 'Copied' : widget.label),
  );
}
