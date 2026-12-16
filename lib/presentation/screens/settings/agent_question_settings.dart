import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/theme.dart';
import '../../../domain/services/agent_notification_privacy.dart';
import '../../../domain/services/auth_service.dart';
import 'settings_components.dart';
import 'settings_selection.dart';

/// Local agent alerts work on mobile even without closed-app push support.
bool get agentQuestionSettingsAvailable =>
    !kIsWeb &&
    (defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS);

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
            insetPadding: const EdgeInsets.symmetric(
              horizontal: FluttyTheme.spacingMd,
              vertical: FluttyTheme.spacingLg,
            ),
            title: Text(
              reply ? 'Reply from notifications?' : 'Show agent questions?',
            ),
            content: Text(
              reply
                  ? 'After you unlock this device, Reply sends your answer '
                        'directly to a connected chat. Never send secrets.\n\n'
                        'Only simple text questions offer Reply. Review choices '
                        'and permissions in the app.'
                  : 'Questions can include private project details that filters '
                        'miss. Anyone who sees your lock screen or notification '
                        'history may read them.\n\n'
                        'For closed-app alerts, enrolled hosts encrypt questions '
                        'for this device. System settings control where they appear.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(
                  reply ? 'Allow quick replies' : 'Show questions',
                  textAlign: TextAlign.center,
                ),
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
    if (!agentQuestionSettingsAvailable) return const SizedBox.shrink();
    final options = ref.watch(agentAlertOptionsProvider);
    final locked = ref.watch(authStateProvider) != AuthState.notConfigured;
    final largeText = MediaQuery.textScalerOf(context).scale(16) > 18;
    return LayoutBuilder(
      builder: (context, constraints) => _buildSection(
        context,
        options,
        locked: locked,
        compact: largeText && constraints.maxWidth < 360,
      ),
    );
  }

  Widget _buildSection(
    BuildContext context,
    AgentAlertOptions options, {
    required bool locked,
    required bool compact,
  }) {
    final show = options.previews && !locked;
    final theme = Theme.of(context);
    final muted = settingsSecondaryColor(context);
    final subtitle = theme.textTheme.bodySmall?.copyWith(
      fontSize: 13,
      color: muted,
    );
    // Keep the prerequisite readable even when the switch is disabled.
    final unavailable = TextStyle(color: muted);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SettingsSectionHeader(title: 'agent questions'),
        SettingsGroupCard(
          children: [
            SwitchListTile(
              key: const ValueKey('agent-question-preview'),
              secondary: compact
                  ? null
                  : Icon(Icons.visibility_outlined, color: muted, size: 22),
              title: Text(
                'Preview questions',
                style: locked ? unavailable : null,
              ),
              subtitle: Text(
                locked
                    ? 'App lock keeps questions private.'
                    : 'Show short agent questions on this device.',
                style: subtitle,
              ),
              value: show,
              onChanged: locked || _saving
                  ? null
                  : (value) => _change(previews: value, reply: false),
            ).forSetting(SettingsControl.previewQuestions),
            SwitchListTile(
              key: const ValueKey('agent-quick-reply'),
              secondary: compact
                  ? null
                  : Icon(Icons.reply, color: muted, size: 22),
              title: Text('Quick replies', style: show ? null : unavailable),
              subtitle: Text(
                show
                    ? 'Unlock to reply to a connected chat.'
                    : 'Requires question previews.',
                style: subtitle,
              ),
              value: show && options.quickReply,
              onChanged: !show || _saving
                  ? null
                  : (value) => _change(previews: true, reply: value),
            ).forSetting(SettingsControl.quickReplies),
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
          padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
          child: _failure == null
              ? Text(
                  'Review permissions in the app. Closed-app alerts never send replies.',
                  style: theme.textTheme.bodySmall?.copyWith(color: muted),
                )
              : Semantics(
                  liveRegion: true,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.error_outline,
                        size: 18,
                        color: theme.colorScheme.error,
                      ),
                      const SizedBox(width: FluttyTheme.spacingSm),
                      Expanded(child: Text(_failure!, style: subtitle)),
                    ],
                  ),
                ),
        ),
      ],
    );
  }
}
