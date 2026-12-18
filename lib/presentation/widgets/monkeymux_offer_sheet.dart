import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';

/// Offers MonkeyMux on the first connection to a host created as a plain
/// shell. Returns whether the user chose it.
///
/// Choosing it also agrees to the helper upload the sheet describes, so the
/// separate install prompt is not shown for a fresh install.
Future<bool> showMonkeyMuxOfferSheet(
  BuildContext context, {
  required String hostLabel,
  required String sessionName,
}) async {
  final accepted = await showModalBottomSheet<bool>(
    context: context,
    useSafeArea: true,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (context) =>
        MonkeyMuxOfferSheet(hostLabel: hostLabel, sessionName: sessionName),
  );
  return accepted ?? false;
}

/// The body of [showMonkeyMuxOfferSheet]; pops true when MonkeyMux is chosen.
class MonkeyMuxOfferSheet extends StatelessWidget {
  /// Creates the sheet for the workspace it would open.
  const MonkeyMuxOfferSheet({
    required this.hostLabel,
    required this.sessionName,
    super.key,
  });

  /// The saved host being offered MonkeyMux.
  final String hostLabel;

  /// The MonkeyMux workspace the host would open.
  final String sessionName;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final muted = theme.textTheme.bodyMedium?.copyWith(
      color: colorScheme.onSurfaceVariant,
    );
    final literal = FluttyTheme.monoStyle.copyWith(
      color: colorScheme.onSurface,
    );
    return SingleChildScrollView(
      // useSafeArea guards only the top; keep the buttons clear of the home
      // indicator and gesture bar.
      padding: EdgeInsets.fromLTRB(
        24,
        0,
        24,
        16 + MediaQuery.viewPaddingOf(context).bottom,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(
              'use MonkeyMux?',
              style: FluttyTheme.displayMono(color: colorScheme.onSurface),
            ),
          ),
          const SizedBox(height: FluttyTheme.spacingXs),
          Text(
            hostLabel,
            style: FluttyTheme.itemTitle(
              theme,
              background: colorScheme.surface,
            ),
          ),
          const SizedBox(height: 16),
          const _Benefit(
            icon: Icons.sync_outlined,
            text: 'Windows stay open and agents keep working when you disconnect.',
          ),
          const _Benefit(
            icon: Icons.chat_bubble_outline,
            text: 'Use one native agent chat for free.',
          ),
          Divider(height: 24, thickness: 1, color: colorScheme.outlineVariant),
          Text.rich(
            TextSpan(
              style: muted,
              children: [
                const TextSpan(text: 'This uploads the MonkeyMux helper to '),
                TextSpan(text: '~/.monkeyssh', style: literal),
                const TextSpan(text: ' on the host and opens workspace '),
                TextSpan(text: sessionName, style: literal),
                const TextSpan(
                  text: '. Change this later under Startup behavior.',
                ),
              ],
            ),
          ),
          const SizedBox(height: FluttyTheme.spacingMd),
          FilledButton(
            key: const ValueKey('monkeymux-offer-accept'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Use MonkeyMux'),
          ),
          const SizedBox(height: 8),
          TextButton(
            key: const ValueKey('monkeymux-offer-decline'),
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Not now'),
          ),
        ],
      ),
    );
  }
}

class _Benefit extends StatelessWidget {
  const _Benefit({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 20, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
