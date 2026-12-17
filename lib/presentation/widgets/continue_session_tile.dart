import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_provider.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../providers/continue_session.dart';
import 'mux_window_label.dart';

/// The single non-reorderable action above Home's saved hosts.
class ContinueSessionTile extends ConsumerWidget {
  /// Opens through Home's normal guarded terminal push.
  const ContinueSessionTile({required this.onOpen, this.onChoose, super.key});

  /// Called only for the same target the user saw.
  final ValueChanged<ContinueTarget> onOpen;

  /// Shows the existing Connections list when there is no unique transport.
  final VoidCallback? onChoose;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final row = ref.watch(continueSessionProvider);
    if (row == null || (row.choose && onChoose == null)) {
      return const SizedBox.shrink();
    }
    final chat = row.target.chat;
    const redact = bool.fromEnvironment('STORE_SCREENSHOT_REDACT_IDENTITIES');
    final label = row.choose
        ? 'Open connections'
        : chat == null
        ? 'Terminal'
        : redact
        ? 'Agent chat'
        : '${acpAppDefinedProviderLabel(chat.providerId) ?? 'Agent'} chat';
    final title = row.choose
        ? 'Choose a connection'
        : 'Continue where you left off';
    final number = row.choose || redact ? null : row.number;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final muted = legibleColor(
      colors.onSurfaceVariant,
      background: theme.scaffoldBackgroundColor,
    );
    final host = redact ? 'Saved host' : row.hostLabel;
    void activate() {
      if (ModalRoute.isCurrentOf(context) == false ||
          ref.read(continueSessionProvider) != row) {
        return;
      }
      if (row.choose) {
        onChoose!();
      } else {
        onOpen(row.target);
      }
    }

    return Semantics(
      container: true,
      button: true,
      label: [
        title,
        host,
        label,
        if (number != null) 'Window $number',
        if (!row.choose && chat != null) 'Last viewed on this device',
      ].join(', '),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: activate,
          child: ExcludeSemantics(
            child: Container(
              constraints: const BoxConstraints(
                minHeight: muxWindowRowMinHeight,
              ),
              padding: const EdgeInsetsDirectional.fromSTEB(14, 10, 16, 10),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: colors.outlineVariant),
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    row.choose ? Icons.link : Icons.history_rounded,
                    size: 20,
                    color: muted,
                  ),
                  const SizedBox(width: FluttyTheme.spacingSm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          style: FluttyTheme.itemTitle(
                            theme,
                            selected: true,
                            fontSize: 15,
                          ),
                        ),
                        const SizedBox(height: FluttyTheme.spacingXs),
                        Wrap(
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: FluttyTheme.spacingSm,
                          runSpacing: FluttyTheme.spacingXs,
                          children: [
                            Text(
                              host,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: FluttyTheme.itemTitle(theme),
                            ),
                            if (!row.choose)
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (number != null) ...[
                                    // Use the navigator's quiet number, even if
                                    // another device selected a different window.
                                    MuxWindowNumber(
                                      index: number,
                                      background:
                                          colors.surfaceContainerHighest,
                                      foreground: legibleColor(
                                        colors.onSurfaceVariant,
                                        background:
                                            colors.surfaceContainerHighest,
                                      ),
                                    ),
                                    const SizedBox(
                                      width: FluttyTheme.spacingXs,
                                    ),
                                  ],
                                  Flexible(
                                    child: Text(
                                      label,
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                            fontSize: 13,
                                            height: 1.35,
                                            color: muted,
                                          ),
                                    ),
                                  ),
                                ],
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: FluttyTheme.spacingSm),
                  Icon(Icons.chevron_right, color: muted),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
