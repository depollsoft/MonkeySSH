import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/services/monkeymux_service.dart';
import 'adaptive_button_row.dart';
import 'agent_tool_icon.dart';

/// Lets the user recognize a stopped workspace before restarting any agents.
class MonkeyMuxRecoveryDialog extends StatefulWidget {
  /// Builds a preview of the windows saved on the remote host.
  const MonkeyMuxRecoveryDialog({
    required this.sessionName,
    required this.offer,
    this.hostLabel,
    super.key,
  });

  /// Name of the stopped MonkeyMux session.
  final String sessionName;

  /// Host that will reopen the windows.
  final String? hostLabel;

  /// The snapshot this decision will apply to.
  final MonkeyMuxRecoveryOffer offer;

  @override
  State<MonkeyMuxRecoveryDialog> createState() =>
      _MonkeyMuxRecoveryDialogState();
}

class _MonkeyMuxRecoveryDialogState extends State<MonkeyMuxRecoveryDialog> {
  static const _previewLimit = 4;
  bool _expanded = false;

  // Keep the last active window visible even if it lies beyond the preview.
  List<MonkeyMuxRecoveryWindow> get _visibleWindows {
    final windows = widget.offer.preview;
    if (_expanded || windows.length <= _previewLimit) return windows;
    final preview = windows.take(_previewLimit).toList();
    final active = windows.indexWhere((window) => window.active);
    if (active >= _previewLimit) preview.last = windows[active];
    return preview;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final muted = theme.textTheme.bodyMedium?.copyWith(
      color: colors.onSurfaceVariant,
    );
    final offer = widget.offer;
    final count = offer.windows == 1 ? '1 window' : '${offer.windows} windows';
    final canExpand = offer.windows > _previewLimit;
    final agents = switch (offer.agents) {
      0 => '',
      1 => ' MonkeyMux will try to resume 1 CLI agent.',
      final n => ' MonkeyMux will try to resume $n CLI agents.',
    };
    final chats = switch (offer.nativeChats) {
      0 => '',
      1 => ' MonkeySSH will try to reopen 1 native chat.',
      final n => ' MonkeySSH will try to reopen $n native chats.',
    };
    final compact = MediaQuery.sizeOf(context).width < 600;
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Flexible(
          fit: compact ? FlexFit.tight : FlexFit.loose,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 24, 24, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Icon(
                    Icons.restore_rounded,
                    size: 32,
                    color: colors.onPrimaryContainer,
                  ),
                ),
                const SizedBox(height: 20),
                Semantics(
                  namesRoute: true,
                  header: true,
                  child: Text(
                    'Restore $count?',
                    style: FluttyTheme.displayMono(
                      fontSize: 22,
                      color: colors.onSurface,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  widget.hostLabel == null
                      ? 'MonkeyMux workspace “${widget.sessionName}” ended.'
                      : 'MonkeyMux workspace “${widget.sessionName}” on ${widget.hostLabel} ended.',
                  style: muted,
                ),
                const SizedBox(height: 18),
                const Divider(height: 1),
                if (canExpand)
                  Semantics(
                    expanded: _expanded,
                    child: TextButton.icon(
                      style: TextButton.styleFrom(
                        alignment: Alignment.centerLeft,
                        foregroundColor: colors.onSurface,
                        padding: EdgeInsets.zero,
                        minimumSize: const Size(48, 48),
                      ),
                      icon: Icon(
                        _expanded ? Icons.expand_less : Icons.expand_more,
                        size: 20,
                      ),
                      label: Text(_expanded ? 'Show fewer' : 'Show all $count'),
                      onPressed: () => setState(() => _expanded = !_expanded),
                    ),
                  ),
                for (final window in _visibleWindows)
                  _SavedWindowRow(
                    window: window,
                    compact: canExpand && !_expanded,
                  ),
                const Divider(height: 1),
                const SizedBox(height: 16),
                Text(
                  'Windows reopen in their last directories.$agents$chats',
                  style: muted,
                ),
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.warning_amber_rounded,
                      color: colors.onTertiaryContainer,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        offer.agents == 0 && offer.nativeChats == 0
                            ? 'Programs and scrollback won’t return.'
                            : 'Other programs and scrollback won’t return.',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: colors.onSurface,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (compact) Divider(height: 1, color: colors.outlineVariant),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
          child: AdaptiveButtonRow(
            children: [
              OutlinedButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Start fresh'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Restore'),
              ),
            ],
          ),
        ),
      ],
    );
    if (compact) {
      return Dialog.fullscreen(
        backgroundColor: theme.scaffoldBackgroundColor,
        child: SafeArea(child: content),
      );
    }
    return Dialog(
      insetPadding: const EdgeInsets.all(16),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: content,
      ),
    );
  }
}

class _SavedWindowRow extends StatelessWidget {
  const _SavedWindowRow({required this.window, required this.compact});

  final bool compact;

  final MonkeyMuxRecoveryWindow window;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 13),
      child: Row(
        children: [
          AgentToolIcon(
            tool: window.tool,
            fallbackIcon: Icons.terminal_rounded,
            color: colors.onSurfaceVariant,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              window.name,
              maxLines: compact ? 1 : null,
              overflow: compact ? TextOverflow.ellipsis : TextOverflow.visible,
              style: FluttyTheme.monoStyle.copyWith(
                fontSize: 15,
                fontWeight: window.active ? FontWeight.w700 : FontWeight.w400,
                color: colors.onSurface,
              ),
            ),
          ),
          if (window.active) ...[
            const SizedBox(width: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 100),
              child: Text(
                'Last active',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: colors.onPrimaryContainer,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
