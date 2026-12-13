import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_provider.dart';
import '../providers/continue_session.dart';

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

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        FluttyTheme.spacingMd,
        FluttyTheme.spacingXs,
        FluttyTheme.spacingMd,
        FluttyTheme.spacingSm,
      ),
      child: Material(
        color: colors.primary.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
        clipBehavior: Clip.antiAlias,
        child: Semantics(
          container: true,
          button: true,
          label: [
            title,
            host,
            label,
            if (number != null) 'Window $number',
            if (!row.choose && chat != null) 'Last viewed on this device',
          ].join(', '),
          child: InkWell(
            onTap: activate,
            child: ExcludeSemantics(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: FluttyTheme.spacingMd,
                  vertical: FluttyTheme.spacingSm + FluttyTheme.spacingXs,
                ),
                child: Row(
                  children: [
                    Icon(
                      row.choose
                          ? Icons.link
                          : chat == null
                          ? Icons.terminal
                          : Icons.chat_bubble_outline,
                      color: colors.primary,
                    ),
                    const SizedBox(width: FluttyTheme.spacingMd),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(title, style: theme.textTheme.titleSmall),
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
                                style: FluttyTheme.displayMono(
                                  fontSize: 14,
                                  color: colors.onSurface,
                                ),
                              ),
                              if (!row.choose)
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (number != null) ...[
                                      _WindowNumber(number),
                                      const SizedBox(
                                        width: FluttyTheme.spacingXs,
                                      ),
                                    ],
                                    Flexible(
                                      child: Text(
                                        label,
                                        style: theme.textTheme.bodyMedium
                                            ?.copyWith(
                                              color: colors.onSurfaceVariant,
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
                    Icon(Icons.chevron_right, color: colors.onSurfaceVariant),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Mirrors the navigator's unselected window number. A numbered chat here
/// is the local choice, not an assertion about the shared active terminal.
class _WindowNumber extends StatelessWidget {
  const _WindowNumber(this.number);
  final int number;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
      padding: const EdgeInsets.symmetric(horizontal: FluttyTheme.spacingXs),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Center(
        widthFactor: 1,
        heightFactor: 1,
        child: Text(
          '$number',
          style: theme.textTheme.labelMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
    );
  }
}
