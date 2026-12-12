import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../domain/models/acp_provider.dart';
import '../providers/continue_session.dart';
import '../providers/entity_list_providers.dart';

/// The single non-reorderable action above Home's saved hosts.
class ContinueSessionTile extends ConsumerWidget {
  /// Opens through Home's normal guarded terminal push.
  const ContinueSessionTile({required this.onOpen, super.key});

  /// Called only for the same target the user saw.
  final ValueChanged<ContinueTarget> onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final target = ref.watch(continueSessionProvider).asData?.value;
    if (target == null) return const SizedBox.shrink();
    final host = ref
        .watch(allHostsProvider)
        .asData
        ?.value
        .where((entry) => entry.id == target.hostId)
        .firstOrNull;
    if (host == null) return const SizedBox.shrink();
    final chat = target.chat;
    final label = chat == null
        ? 'Terminal'
        : '${acpAppDefinedProviderLabel(chat.providerId) ?? 'Agent'} chat';
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      child: Material(
        color: theme.colorScheme.primary.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          leading: Icon(
            chat == null ? Icons.terminal : Icons.chat_bubble_outline,
            color: theme.colorScheme.primary,
          ),
          title: Text(
            'Continue where you left off',
            style: theme.textTheme.titleSmall,
          ),
          subtitle: Text(
            '$label · ${host.label}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () {
            if (ModalRoute.isCurrentOf(context) == false ||
                ref.read(continueSessionProvider).asData?.value != target) {
              return;
            }
            onOpen(target);
          },
        ),
      ),
    );
  }
}
