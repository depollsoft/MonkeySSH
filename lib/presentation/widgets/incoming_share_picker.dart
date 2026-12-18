import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/app_link_navigation.dart';
import '../../app/auth_lifecycle_controller.dart';
import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../domain/models/acp_provider.dart';
import '../../domain/models/acp_recent_session.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/services/acp_session_manager.dart';
import '../../domain/services/app_review_demo_service.dart';
import '../../domain/services/auth_service.dart';
import '../models/incoming_share.dart';
import '../providers/entity_list_providers.dart';
import '../screens/settings/settings_components.dart'
    show SettingsGroupCard, SettingsSectionHeader;
import 'acp_launch_routes.dart';
import 'acp_new_session_sheet.dart';
import 'acp_resource_chip.dart';
import 'acp_session_presentation.dart';
import 'acp_session_switcher.dart';
import 'agent_tool_icon.dart';
import 'incoming_share.dart';

/// Reviews a saved share. Host setup sits above this sheet so cancelling
/// setup never dismisses or consumes the item underneath it.
class IncomingSharePicker extends ConsumerStatefulWidget {
  /// Creates the picker for an already staged item.
  const IncomingSharePicker({
    required this.item,
    required this.expiresAt,
    required this.onAddHost,
    required this.onSessionSheet,
    this.isCurrent,
    super.key,
  });

  /// The file, text or link being shared.
  final IncomingShare item;

  /// Opens the standard host editor without releasing this item.
  final VoidCallback onAddHost;

  /// Keeps the share-owned session form subject to lock and expiry.
  final ShareRouteRegistration onSessionSheet;

  /// Remains valid while the setup form covers this picker.
  final bool Function()? isCurrent;

  /// Absolute deadline, including time in the native inbox.
  final DateTime expiresAt;

  @override
  ConsumerState<IncomingSharePicker> createState() =>
      _IncomingSharePickerState();
}

enum _HostChoice { agent, upload, terminal }

class _IncomingSharePickerState extends ConsumerState<IncomingSharePicker> {
  _HostChoice? _choice;
  bool _launching = false;
  String? _error;
  Future<List<AcpRecentSessionRef>>? _recents;

  bool get _current =>
      mounted &&
      ModalRoute.isCurrentOf(context) == true &&
      appLinkNavigationAllowed(ref.read(authStateProvider));

  void _select(AcpSessionKey key, Host host) {
    if (!_current || key.hostId != host.id || key.acpSessionId.isEmpty) return;
    Navigator.pop(context, ShareDestination.agent(key, hostLabel: host.label));
  }

  Future<void> _start(Host host) async {
    if (_launching || !_current) return;
    setState(() {
      _launching = true;
      _error = null;
    });
    try {
      final launch = await showAcpNewSessionSheet(
        context,
        initialHostId: host.id,
        lockHost: true,
        allowPresetPrompt: false,
        registerShareRoute: widget.onSessionSheet,
        isShareCurrent: widget.isCurrent,
      );
      if (launch == null || !_current) return;
      var key = launch.key;
      if (key.acpSessionId.isEmpty) {
        final result = await launch.outcome;
        if (!_current) return;
        if (result is! AcpSessionLaunchStarted ||
            result.key.acpSessionId.isEmpty ||
            result.key.bridge != key.bridge ||
            result.key.providerId != key.providerId) {
          _error =
              'Couldn’t start the agent. Choose another session or try again.';
          return;
        }
        key = result.key;
      }
      _select(key, host);
    } on Exception {
      _error = 'Couldn’t open the agent. Check the connection and try again.';
    } finally {
      if (mounted) setState(() => _launching = false);
    }
  }

  void _backToAgents() => setState(() {
    _choice = null;
    _error = null;
  });

  void _chooseHost(Host host, _HostChoice choice) {
    if (choice == _HostChoice.agent) {
      unawaited(_start(host));
      return;
    }
    Navigator.pop(
      context,
      ShareDestination.host(
        host.id,
        hostLabel: host.label,
        upload: choice == _HostChoice.upload,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!appLinkNavigationAllowed(ref.watch(authStateProvider))) {
      return const SizedBox.shrink();
    }
    final hosts = ref.watch(allHostsProvider);
    final item = widget.item;
    final file = item.attachment;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final time = MaterialLocalizations.of(context).formatTimeOfDay(
      TimeOfDay.fromDateTime(widget.expiresAt.toLocal()),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    final icon = file != null
        ? (file.mimeType?.startsWith('image/') == true
              ? Icons.image_outlined
              : Icons.insert_drive_file_outlined)
        : item.linkHost != null
        ? Icons.link
        : Icons.notes;
    final size = file == null ? null : formatResourceSize(file.bytes.length);
    final captioned = file != null && item.text.isNotEmpty;
    final compact =
        MediaQuery.sizeOf(context).width < 360 ||
        MediaQuery.textScalerOf(context).scale(14) > 18;
    final discard = TextButton(
      style: TextButton.styleFrom(foregroundColor: colors.onSurfaceVariant),
      onPressed: () => Navigator.pop(context),
      child: const Text('Discard'),
    );
    final content = SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(
            FluttyTheme.spacingMd,
            0,
            FluttyTheme.spacingMd,
            FluttyTheme.spacingMd,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(icon, color: colors.onSurfaceVariant),
                  const SizedBox(width: FluttyTheme.spacingMd),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.summary,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: file != null || item.linkHost != null
                              ? FluttyTheme.monoStyle.copyWith(
                                  color: colors.onSurface,
                                  fontSize: 15,
                                  fontWeight: FontWeight.w500,
                                )
                              : theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: FluttyTheme.spacingXs),
                        Semantics(
                          label: [
                            ?size,
                            if (captioned) 'With caption',
                            'Expires at $time',
                          ].join(' · '),
                          excludeSemantics: true,
                          child: DefaultTextStyle.merge(
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                            child: Wrap(
                              spacing: FluttyTheme.spacingMd,
                              runSpacing: FluttyTheme.spacingXs,
                              children: [
                                if (size != null) Text(size),
                                if (captioned) const Text('With caption'),
                                Wrap(
                                  spacing: FluttyTheme.spacingXs,
                                  children: [
                                    const Text('Expires at'),
                                    Text(time),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (!compact) ...[
                    const SizedBox(width: FluttyTheme.spacingSm),
                    discard,
                  ],
                ],
              ),
              if (compact)
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: discard,
                ),
              Divider(
                height: FluttyTheme.spacingXl,
                thickness: 1,
                color: colors.outlineVariant,
              ),
              hosts.when(
                data: (all) => _destinations([
                  for (final host in all)
                    if (host.hostname.trim().isNotEmpty &&
                        !isAppReviewDemoHost(host))
                      host,
                ]),
                loading: () => const LinearProgressIndicator(
                  semanticsLabel: 'Loading hosts',
                ),
                error: (_, _) => Column(
                  children: [
                    const Text(
                      'Couldn’t load saved hosts. Your share is still here.',
                    ),
                    TextButton(
                      onPressed: () => ref.invalidate(allHostsProvider),
                      child: const Text('Retry'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return PopScope<ShareDestination>(
      canPop: _choice == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _choice != null) _backToAgents();
      },
      child: content,
    );
  }

  Widget _heading(String title) => Semantics(
    header: true,
    child: Text(
      title,
      style: FluttyTheme.displayMono(
        fontSize: 18,
        color: Theme.of(context).colorScheme.onSurface,
      ),
    ),
  );

  Widget _destinations(List<Host> hosts) {
    if (hosts.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _heading('add a host to continue'),
          const SizedBox(height: FluttyTheme.spacingSm),
          Text(
            'Saved on this device. Choose a destination after setup.',
            style: Theme.of(context).textTheme.bodyMedium,
          ),
          const SizedBox(height: FluttyTheme.spacingLg),
          FilledButton.icon(
            onPressed: widget.onAddHost,
            icon: const Icon(Icons.add),
            label: const Text('Add Host'),
          ),
        ],
      );
    }
    if (_launching) {
      return const LinearProgressIndicator(semanticsLabel: 'Starting agent');
    }
    final choice = _choice;
    if (choice != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SettingsSectionHeader(
            topPadding: 0,
            title: switch (choice) {
              _HostChoice.agent => 'agent host',
              _HostChoice.upload => 'upload to host',
              _HostChoice.terminal => 'terminal host',
            },
          ),
          if (_error case final message?) Text(message),
          SettingsGroupCard(
            children: [
              for (final host in hosts)
                ListTile(
                  minVerticalPadding: 12,
                  title: Text(
                    host.label,
                    style: FluttyTheme.itemTitle(
                      Theme.of(context),
                      background: Theme.of(context)
                          .colorScheme
                          .surfaceContainerHighest,
                      fontSize: 15,
                    ),
                  ),
                  subtitle: ShareEndpoint(
                    username: host.username,
                    hostname: host.hostname,
                    portNumber: host.port == 22 ? null : host.port,
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _chooseHost(host, choice),
                ),
            ],
          ),
          const SizedBox(height: FluttyTheme.spacingSm),
          TextButton(
            onPressed: _backToAgents,
            child: const Text('Back to agents'),
          ),
        ],
      );
    }
    final manager = ref.watch(acpSessionManagerProvider);
    final state =
        ref.watch(acpSessionManagerStateProvider).asData?.value ??
        manager.state;
    final byId = {for (final host in hosts) host.id: host};
    final upload = widget.item.attachment != null;
    return FutureBuilder<List<AcpRecentSessionRef>>(
      future: _recents ??= manager.loadRecentSessions(),
      builder: (context, snapshot) => Consumer(
        builder: (context, ref, _) {
          final entries =
              buildAcpSwitcherEntries(
                sessions: state.sessions,
                recents: visibleAcpRecents(ref, snapshot.data ?? const []),
              ).where((entry) {
                final key = entry.session?.key ?? entry.recent!.key;
                return key.acpSessionId.isNotEmpty &&
                    byId.containsKey(key.hostId);
              }).toList();
          // Prefer the user's current conversation, then live and recent
          // chats. Keep the switcher's order within each group.
          final ordered = [
            for (final entry in entries)
              if (entry.keyValue == state.selectedKey) entry,
            for (final live in [true, false])
              for (final entry in entries)
                if (entry.keyValue != state.selectedKey &&
                    (entry.session?.isLive ?? false) == live)
                  entry,
          ];
          Host hostFor(AcpSwitcherEntry entry) =>
              byId[entry.session?.key.hostId ?? entry.recent!.hostId]!;
          final hostLabels = <String, int>{};
          for (final host in hosts) {
            hostLabels.update(
              host.label,
              (count) => count + 1,
              ifAbsent: () => 1,
            );
          }
          // Compare the identity the user can actually see. Two saved hosts
          // may have the same name, and two provider IDs the same label.
          Object minuteKey(AcpSwitcherEntry entry) {
            final host = hostFor(entry);
            final local =
                (entry.session?.lastActivityAt ?? entry.recent!.lastActivityAt)
                    .toLocal();
            return (
              entry.title,
              host.label,
              host.username,
              host.hostname,
              host.port,
              _providerLabel(entry),
              acpCwdSummary(entry.session?.cwd ?? entry.recent?.cwd),
              local.year,
              local.month,
              local.day,
              local.hour,
              local.minute,
            );
          }

          final minutes = <Object, int>{};
          final names = <String, int>{};
          for (final entry in ordered) {
            minutes.update(
              minuteKey(entry),
              (count) => count + 1,
              ifAbsent: () => 1,
            );
            names.update(entry.title, (count) => count + 1, ifAbsent: () => 1);
          }
          final newLabel = hosts.length == 1
              ? 'New session on ${hosts.single.label}'
              : 'New session';
          void start() {
            if (hosts.length == 1) {
              unawaited(_start(hosts.single));
            } else {
              setState(() {
                _error = null;
                _choice = _HostChoice.agent;
              });
            }
          }

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SettingsSectionHeader(title: 'agent drafts', topPadding: 0),
              if (snapshot.hasError)
                const Text('Couldn’t load recent sessions.'),
              if (_error case final message?) Text(message),
              if (ordered.isEmpty) ...[
                const Text('Review the draft before you tap Send.'),
                const SizedBox(height: FluttyTheme.spacingMd),
                FilledButton.icon(
                  onPressed: start,
                  icon: const Icon(Icons.add),
                  label: Text(newLabel),
                ),
              ] else ...[
                SettingsGroupCard(
                  dividerIndent: 56,
                  children: [
                    for (final entry in ordered)
                      _chatRow(
                        entry,
                        hostFor(entry),
                        current: entry.keyValue == state.selectedKey,
                        duplicateTitle: names[entry.title]! > 1,
                        sameMinute: minutes[minuteKey(entry)]! > 1,
                        showEndpoint: hostLabels[hostFor(entry).label]! > 1,
                      ),
                  ],
                ),
                const SizedBox(height: FluttyTheme.spacingMd),
                OutlinedButton.icon(
                  onPressed: start,
                  icon: const Icon(Icons.add),
                  label: Text(newLabel),
                ),
              ],
              const SizedBox(height: FluttyTheme.spacingXs),
              TextButton.icon(
                onPressed: () => setState(() {
                  _error = null;
                  _choice = upload ? _HostChoice.upload : _HostChoice.terminal;
                }),
                icon: Icon(upload ? Icons.folder_outlined : Icons.terminal),
                label: Text(
                  upload ? 'Upload file with SFTP…' : 'Review in terminal…',
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  String? _providerLabel(AcpSwitcherEntry entry) =>
      entry.session?.providerLabel ??
      acpAppDefinedProviderLabel(
        (entry.session?.key ?? entry.recent!.key).providerId,
      );

  Widget _chatRow(
    AcpSwitcherEntry entry,
    Host host, {
    required bool current,
    required bool duplicateTitle,
    required bool sameMinute,
    required bool showEndpoint,
  }) {
    final live = entry.session?.isLive == true;
    final status = current && live
        ? 'Current'
        : live
        ? 'Connected'
        : 'Recent';
    final activity =
        entry.session?.lastActivityAt ?? entry.recent!.lastActivityAt;
    final localizations = MaterialLocalizations.of(context);
    final local = activity.toLocal();
    final when = duplicateTitle
        ? '${localizations.formatShortDate(local)} · ${localizations.formatTimeOfDay(TimeOfDay.fromDateTime(local))}'
        : acpRelativeTime(activity, now: ref.read(dateTimeNowProvider)());
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final fill = current
        ? scheme.primaryContainer
        : scheme.surfaceContainerHighest;
    final ink = current ? scheme.onPrimaryContainer : scheme.onSurfaceVariant;
    final provider = _providerLabel(entry);
    final identity = [host.label, ?provider].join(' · ');
    final folder = acpCwdSummary(entry.session?.cwd ?? entry.recent?.cwd);
    final suffix = sameMinute
        ? '  #${sha256.convert(utf8.encode(entry.keyValue)).toString().substring(0, 6)}'
        : '';
    final detailStyle = FluttyTheme.monoStyle.copyWith(
      color: ink,
      fontSize: 12,
    );
    return Semantics(
      selected: current,
      child: ListTile(
        shape: const RoundedRectangleBorder(),
        tileColor: current ? fill : null,
        minVerticalPadding: 12,
        horizontalTitleGap: FluttyTheme.spacingSm,
        leading: AgentToolIcon(
          toolName: provider,
          color: ink,
          fallbackIcon: live ? Icons.chat_bubble_outline : Icons.history,
        ),
        title: Text(
          entry.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: current
              ? theme.textTheme.bodyMedium?.copyWith(
                  color: ink,
                  fontSize: 15,
                  fontWeight: FontWeight.w500,
                )
              : FluttyTheme.itemTitle(theme, background: fill, fontSize: 15),
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(
              label: '$identity · $folder',
              excludeSemantics: true,
              child: Wrap(
                spacing: FluttyTheme.spacingSm,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    identity,
                    style: theme.textTheme.bodyMedium?.copyWith(color: ink),
                  ),
                  Text(
                    folder,
                    style: detailStyle,
                    textDirection: TextDirection.ltr,
                  ),
                ],
              ),
            ),
            if (showEndpoint)
              ShareEndpoint(
                username: host.username,
                hostname: host.hostname,
                portNumber: host.port,
                style: detailStyle,
              ),
            const SizedBox(height: FluttyTheme.spacingXs),
            Text('$status · $when$suffix', style: detailStyle),
          ],
        ),
        trailing: Icon(Icons.chevron_right, color: ink),
        onTap: () => _select(entry.session?.key ?? entry.recent!.key, host),
      ),
    );
  }
}
