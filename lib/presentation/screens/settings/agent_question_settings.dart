import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/theme.dart';
import '../../../domain/services/agent_notification_privacy.dart';
import '../../../domain/services/auth_service.dart';
import 'settings_components.dart';

/// Device-local privacy controls, independent of push delivery.
class AgentQuestionSettings extends ConsumerStatefulWidget {
  /// Creates the agent question section.
  const AgentQuestionSettings({super.key});

  @override
  ConsumerState<AgentQuestionSettings> createState() =>
      _AgentQuestionSettingsState();
}

class _AgentQuestionSettingsState extends ConsumerState<AgentQuestionSettings> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        ref.read(agentAlertOptionsProvider.notifier).refresh().ignore();
      }
    });
  }

  bool _saving = false;
  String? _failure;

  Future<void> _change({required bool previews, required bool reply}) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _failure = null;
    });
    try {
      final privacy = ref.read(agentAlertOptionsProvider.notifier);
      final revision = privacy.revision;
      final current = ref.read(agentAlertOptionsProvider);
      final enabling =
          previews && (!current.previews || reply && !current.quickReply);
      if (enabling) {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            scrollable: true,
            title: Text(
              reply
                  ? 'Reply from notifications?'
                  : 'Show questions on this device?',
            ),
            content: Text(
              reply
                  ? 'An unlocked device can send your reply straight to the agent in a connected chat. Only complete, supported questions offer Reply. Never enter secrets here. Permissions always open in the app.'
                  : 'Questions can contain private project details. Filters can miss sensitive text. Anyone who sees your notifications, lock screen or notification history may read it.\n\nFor closed-app alerts, enrolled hosts encrypt the question for this device. Your system settings control where it appears.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(reply ? 'Allow quick replies' : 'Show questions'),
              ),
            ],
          ),
        );
        if (!mounted || confirmed != true) return;
      }
      if (!mounted) return;
      if (previews &&
          (ref.read(authStateProvider) != AuthState.notConfigured ||
              await ref.read(authServiceProvider).isAuthEnabled())) {
        if (mounted) {
          setState(() => _failure = 'App lock keeps questions private.');
        }
        return;
      }
      if (!mounted || revision != privacy.revision) return;
      await privacy.set(previews: previews, quickReply: reply);
    } on Object {
      if (mounted) {
        setState(
          () => _failure = 'Could not save notification privacy. Unlock this device and try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      return const SizedBox.shrink();
    }
    final options = ref.watch(agentAlertOptionsProvider);
    final locked = ref.watch(authStateProvider) != AuthState.notConfigured;
    final show = options.previews && !locked;
    final theme = Theme.of(context);
    final muted = settingsSecondaryColor(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SettingsSectionHeader(title: 'agent questions'),
        SettingsGroupCard(
          children: [
            SwitchListTile(
              key: const ValueKey('agent-question-preview'),
              secondary: Icon(
                Icons.visibility_outlined,
                color: muted,
                size: 22,
              ),
              title: const Text('Preview questions'),
              subtitle: Text(
                locked ? 'App lock keeps requests private.' : 'Show short questions, including encrypted alerts from enrolled hosts.',
              ),
              value: show,
              onChanged: locked || _saving
                  ? null
                  : (value) => _change(previews: value, reply: false),
            ),
            SwitchListTile(
              key: const ValueKey('agent-quick-reply'),
              secondary: Icon(Icons.reply, color: muted, size: 22),
              title: const Text('Quick replies'),
              subtitle: Text(
                show
                    ? 'Reply to a connected chat after device unlock.'
                    : 'Requires question previews.',
              ),
              value: show && options.quickReply,
              onChanged: !show || _saving
                  ? null
                  : (value) => _change(previews: true, reply: value),
            ),
            Padding(
              padding: const EdgeInsets.all(FluttyTheme.spacingMd),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Example notification',
                    style: theme.textTheme.labelMedium?.copyWith(color: muted),
                  ),
                  const SizedBox(height: FluttyTheme.spacingXs),
                  Text(
                    show
                        ? 'Which environment should I deploy to?'
                        : 'An agent is waiting for your answer.',
                    style: theme.textTheme.bodyLarge,
                  ),
                ],
              ),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Text(
            _failure ?? 'Permissions always open for review. Closed-app alerts never send an answer.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: _failure == null ? muted : theme.colorScheme.error,
            ),
          ),
        ),
      ],
    );
  }
}
