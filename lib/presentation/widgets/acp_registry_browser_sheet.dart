import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_provider.dart';
import '../../domain/models/acp_registry.dart';
import '../../domain/services/acp_provider_service.dart';
import '../../domain/services/acp_registry_service.dart';
import '../screens/acp_custom_providers_screen.dart';
import 'brand_empty_state.dart';
import 'brand_error_state.dart';

/// Opens the Official ACP Registry browser as a modal bottom sheet.
///
/// Returns an **unapproved** [AcpCustomProviderDefinition] draft when the user
/// selects an agent and distribution channel to configure, or `null` if
/// dismissed. Callers must pass the returned draft through the custom provider
/// editor and SHA-256 command approval sheet before the agent can launch.
Future<AcpCustomProviderDefinition?> showAcpRegistryBrowserSheet(
  BuildContext context,
) => showModalBottomSheet<AcpCustomProviderDefinition>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (_) => const AcpRegistryBrowserSheet(),
);

/// Interactive modal sheet for browsing the Official ACP Registry, inspecting
/// distribution channels and binary install commands, and creating a custom
/// provider draft for review.
class AcpRegistryBrowserSheet extends ConsumerStatefulWidget {
  /// Creates an [AcpRegistryBrowserSheet].
  const AcpRegistryBrowserSheet({super.key});

  @override
  ConsumerState<AcpRegistryBrowserSheet> createState() =>
      _AcpRegistryBrowserSheetState();
}

class _AcpRegistryBrowserSheetState
    extends ConsumerState<AcpRegistryBrowserSheet> {
  final _searchController = TextEditingController();
  final _binaryPathController = TextEditingController();

  AcpRegistryCatalog? _catalog;
  String? _error;
  var _loading = true;
  var _refreshing = false;
  String _query = '';

  AcpRegistryAgent? _selectedAgent;
  AcpRegistryDistributionKind? _selectedKind;
  String? _selectedPlatform;
  var _copiedInstallCommand = false;
  String? _configureError;

  @override
  void initState() {
    super.initState();
    unawaited(_loadCatalog());
  }

  @override
  void dispose() {
    _searchController.dispose();
    _binaryPathController.dispose();
    super.dispose();
  }

  Future<void> _loadCatalog({bool forceRefresh = false}) async {
    setState(() {
      if (_catalog == null) {
        _loading = true;
      } else {
        _refreshing = true;
      }
      _error = null;
    });
    try {
      final catalog = await ref
          .read(acpRegistryServiceProvider)
          .fetchCatalog(forceRefresh: forceRefresh);
      if (!mounted) return;
      setState(() {
        _catalog = catalog;
        _loading = false;
        _refreshing = false;
        _error = null;
      });
    } on AcpRegistryFetchException catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _refreshing = false;
        _error = error.message;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _refreshing = false;
        _error = 'Could not load the ACP Registry.';
      });
    }
  }

  void _selectAgent(AcpRegistryAgent agent) {
    final kinds = agent.distribution.availableKinds;
    final initialKind = kinds.first;
    final platforms = _sortedPlatforms(agent.distribution.binaries);
    final initialPlatform = platforms.isEmpty ? null : platforms.first;
    setState(() {
      _selectedAgent = agent;
      _selectedKind = initialKind;
      _selectedPlatform = initialPlatform;
      _copiedInstallCommand = false;
      _configureError = null;
    });
    _syncBinaryPath(agent, initialPlatform);
  }

  void _clearSelection() {
    setState(() {
      _selectedAgent = null;
      _selectedKind = null;
      _selectedPlatform = null;
      _copiedInstallCommand = false;
      _configureError = null;
    });
  }

  void _selectKind(AcpRegistryDistributionKind kind) {
    final agent = _selectedAgent;
    if (agent == null) return;
    setState(() {
      _selectedKind = kind;
      _copiedInstallCommand = false;
      _configureError = null;
    });
    if (kind == AcpRegistryDistributionKind.binary) {
      _syncBinaryPath(agent, _selectedPlatform);
    }
  }

  void _selectPlatform(String platformKey) {
    final agent = _selectedAgent;
    if (agent == null) return;
    setState(() {
      _selectedPlatform = platformKey;
      _copiedInstallCommand = false;
      _configureError = null;
    });
    _syncBinaryPath(agent, platformKey);
  }

  void _syncBinaryPath(AcpRegistryAgent agent, String? platformKey) {
    // Leave blank instead of prefilling a ~/... path that POSIX launchers
    // would single-quote verbatim; the host install command prints the exact
    // resolved absolute path to paste here.
    _binaryPathController.text = '';
  }

  Future<void> _copyInstallCommand(String command) async {
    await Clipboard.setData(ClipboardData(text: command));
    if (!mounted) return;
    setState(() => _copiedInstallCommand = true);
  }

  void _configureSelected(List<AcpCustomProviderDefinition> existingProviders) {
    final agent = _selectedAgent;
    final kind = _selectedKind;
    if (agent == null || kind == null) return;
    try {
      final draft = agent.toCustomProviderDefinition(
        distributionKind: kind,
        platformKey: kind == AcpRegistryDistributionKind.binary
            ? _selectedPlatform
            : null,
        installedBinaryPath: kind == AcpRegistryDistributionKind.binary
            ? _binaryPathController.text
            : null,
        takenIds: {for (final provider in existingProviders) provider.id},
      );
      Navigator.of(context).pop(draft);
    } on FormatException catch (error) {
      setState(() => _configureError = error.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final existingProviders =
        ref.watch(acpCustomProvidersProvider).asData?.value ??
        const <AcpCustomProviderDefinition>[];
    final screenHeight = MediaQuery.sizeOf(context).height;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final sheetHeight = math.max<double>(
      0,
      math.min(screenHeight * 0.85, screenHeight - bottomInset),
    );
    final selectedAgent = _selectedAgent;

    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: sheetHeight,
          child: selectedAgent == null
              ? _buildCatalogView(context, existingProviders)
              : _buildAgentDetailView(
                  context,
                  selectedAgent,
                  existingProviders,
                ),
        ),
      ),
    );
  }

  Widget _buildCatalogView(
    BuildContext context,
    List<AcpCustomProviderDefinition> existingProviders,
  ) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final catalog = _catalog;
    final filtered = catalog?.search(_query) ?? const <AcpRegistryAgent>[];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            FluttyTheme.spacingLg,
            0,
            FluttyTheme.spacingSm,
            FluttyTheme.spacingSm,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        'acp registry',
                        style: FluttyTheme.displayMono(
                          fontSize: 18,
                          color: colorScheme.onSurface,
                        ),
                      ),
                    ),
                    Text(
                      'Official catalog of ACP-compatible agents',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Refresh registry',
                onPressed: _loading || _refreshing
                    ? null
                    : () => unawaited(_loadCatalog(forceRefresh: true)),
                icon: _refreshing
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh),
              ),
              IconButton(
                tooltip: 'Close',
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: FluttyTheme.spacingLg,
          ),
          child: TextField(
            key: const ValueKey('acp-registry-search'),
            controller: _searchController,
            onChanged: (value) => setState(() => _query = value),
            decoration: InputDecoration(
              hintText: 'Search by name, ID, description, or author',
              prefixIcon: const Icon(Icons.search, size: 20),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      tooltip: 'Clear search',
                      icon: const Icon(Icons.clear, size: 18),
                      onPressed: () {
                        _searchController.clear();
                        setState(() => _query = '');
                      },
                    ),
              isDense: true,
            ),
          ),
        ),
        const SizedBox(height: FluttyTheme.spacingSm),
        Expanded(
          child: _buildCatalogBody(
            context,
            catalog: catalog,
            filtered: filtered,
            existingProviders: existingProviders,
          ),
        ),
      ],
    );
  }

  Widget _buildCatalogBody(
    BuildContext context, {
    required AcpRegistryCatalog? catalog,
    required List<AcpRegistryAgent> filtered,
    required List<AcpCustomProviderDefinition> existingProviders,
  }) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && catalog == null) {
      return BrandErrorState(
        title: 'couldn’t load registry',
        message: _error,
        onRetry: () => unawaited(_loadCatalog(forceRefresh: true)),
      );
    }
    if (catalog == null || catalog.agents.isEmpty) {
      return const Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.all(FluttyTheme.spacingLg),
          child: BrandEmptyState(
            title: 'no agents available',
            message: 'The ACP Registry returned no supported agents.',
          ),
        ),
      );
    }
    if (filtered.isEmpty) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(FluttyTheme.spacingLg),
          child: BrandEmptyState(
            title: 'no matching agents',
            message: 'Try a different name, ID, or author.',
            primaryLabel: 'Clear search',
            primaryIcon: Icons.clear,
            onPrimary: () {
              _searchController.clear();
              setState(() => _query = '');
            },
          ),
        ),
      );
    }

    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              FluttyTheme.spacingLg,
              0,
              FluttyTheme.spacingLg,
              FluttyTheme.spacingSm,
            ),
            child: Text(
              _error!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          ),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.fromLTRB(
              FluttyTheme.spacingLg,
              FluttyTheme.spacingXs,
              FluttyTheme.spacingLg,
              FluttyTheme.spacingLg,
            ),
            itemCount: filtered.length,
            separatorBuilder: (_, _) =>
                const SizedBox(height: FluttyTheme.spacingSm),
            itemBuilder: (context, index) {
              final agent = filtered[index];
              final configured = isAcpRegistryAgentConfigured(
                agent,
                existingProviders,
              );
              return _RegistryAgentCard(
                key: ValueKey('acp-registry-agent-${agent.id}'),
                agent: agent,
                alreadyAdded: configured,
                onTap: () => _selectAgent(agent),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildAgentDetailView(
    BuildContext context,
    AcpRegistryAgent agent,
    List<AcpCustomProviderDefinition> existingProviders,
  ) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final availableKinds = agent.distribution.availableKinds;
    final selectedKind = _selectedKind ?? availableKinds.first;
    final alreadyAdded = isAcpRegistryAgentConfigured(agent, existingProviders);
    final platforms = _sortedPlatforms(agent.distribution.binaries);
    final selectedPlatform =
        _selectedPlatform ?? (platforms.isEmpty ? null : platforms.first);
    final selectedBinary = selectedPlatform == null
        ? null
        : agent.distribution.binaries[selectedPlatform];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            FluttyTheme.spacingSm,
            0,
            FluttyTheme.spacingSm,
            FluttyTheme.spacingSm,
          ),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Back to registry',
                onPressed: _clearSelection,
                icon: const Icon(Icons.arrow_back),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      agent.name,
                      style: FluttyTheme.monoStyle.copyWith(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      '${agent.id} · v${agent.version}',
                      style: FluttyTheme.monoStyle.copyWith(
                        fontSize: 12,
                        color: colorScheme.onSurfaceVariant,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Close',
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close),
              ),
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(
              FluttyTheme.spacingLg,
              FluttyTheme.spacingXs,
              FluttyTheme.spacingLg,
              FluttyTheme.spacingLg,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (agent.description.isNotEmpty) ...[
                  Text(agent.description, style: theme.textTheme.bodyMedium),
                  const SizedBox(height: FluttyTheme.spacingSm),
                ],
                if (agent.authors.isNotEmpty || agent.license.isNotEmpty)
                  Text(
                    [
                      if (agent.authors.isNotEmpty)
                        'By ${agent.authors.join(', ')}',
                      if (agent.license.isNotEmpty) agent.license,
                    ].join(' · '),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                if (agent.repository != null) ...[
                  const SizedBox(height: FluttyTheme.spacingXs),
                  Text(
                    agent.repository!,
                    style: FluttyTheme.monoStyle.copyWith(
                      fontSize: 12,
                      color: colorScheme.onSurfaceVariant,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
                if (alreadyAdded) ...[
                  const SizedBox(height: FluttyTheme.spacingMd),
                  _InfoCallout(
                    icon: Icons.check_circle_outline,
                    color: colorScheme.primary,
                    text:
                        'Already added in Custom Agents. You can still add '
                        'another configuration for this agent.',
                  ),
                ],
                const SizedBox(height: FluttyTheme.spacingMd),
                Text('Distribution', style: theme.textTheme.labelLarge),
                const SizedBox(height: FluttyTheme.spacingSm),
                if (availableKinds.length > 1)
                  SegmentedButton<AcpRegistryDistributionKind>(
                    key: const ValueKey('acp-registry-distribution-selector'),
                    segments: [
                      for (final kind in availableKinds)
                        ButtonSegment(
                          value: kind,
                          label: Text(_distributionLabel(kind)),
                        ),
                    ],
                    selected: {selectedKind},
                    showSelectedIcon: false,
                    onSelectionChanged: (selection) =>
                        _selectKind(selection.single),
                  )
                else
                  Align(
                    alignment: Alignment.centerLeft,
                    child: _RegistryPill(
                      label: _distributionLabel(selectedKind),
                    ),
                  ),
                const SizedBox(height: FluttyTheme.spacingMd),
                switch (selectedKind) {
                  AcpRegistryDistributionKind.npx => _buildPackageDetails(
                    context,
                    executable: 'npx',
                    target: agent.distribution.npx!,
                    prependYesFlag: true,
                  ),
                  AcpRegistryDistributionKind.uvx => _buildPackageDetails(
                    context,
                    executable: 'uvx',
                    target: agent.distribution.uvx!,
                    prependYesFlag: false,
                  ),
                  AcpRegistryDistributionKind.binary => _buildBinaryDetails(
                    context,
                    agent: agent,
                    platforms: platforms,
                    selectedPlatform: selectedPlatform,
                    target: selectedBinary,
                  ),
                },
                const SizedBox(height: FluttyTheme.spacingMd),
                _InfoCallout(
                  icon: Icons.gpp_maybe_outlined,
                  color: colorScheme.tertiary,
                  text:
                      'Next, MonkeySSH opens the custom agent editor and asks '
                      'you to approve the exact command and SHA-256 '
                      'fingerprint before anything can run.',
                ),
                if (_configureError != null) ...[
                  const SizedBox(height: FluttyTheme.spacingMd),
                  Text(
                    _configureError!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colorScheme.error,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            FluttyTheme.spacingLg,
            FluttyTheme.spacingSm,
            FluttyTheme.spacingLg,
            FluttyTheme.spacingMd,
          ),
          child: FilledButton.icon(
            key: const ValueKey('acp-registry-configure'),
            onPressed: () => _configureSelected(existingProviders),
            icon: const Icon(Icons.arrow_forward, size: 18),
            label: const Text('Review & Add'),
          ),
        ),
      ],
    );
  }

  Widget _buildPackageDetails(
    BuildContext context, {
    required String executable,
    required AcpRegistryPackageTarget target,
    required bool prependYesFlag,
  }) {
    final theme = Theme.of(context);
    final argv = <String>[
      executable,
      if (prependYesFlag) '--yes',
      target.package,
      ...target.args,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Launch command', style: theme.textTheme.labelLarge),
        const SizedBox(height: FluttyTheme.spacingXs),
        _MonoBox(
          key: const ValueKey('acp-registry-launch-preview'),
          text: formatAcpArgvForDisplay(argv),
        ),
        if (target.env.isNotEmpty) ...[
          const SizedBox(height: FluttyTheme.spacingMd),
          Text(
            'Environment variables referenced',
            style: theme.textTheme.labelLarge,
          ),
          const SizedBox(height: FluttyTheme.spacingXs),
          Text(
            target.env.keys.join('  '),
            style: FluttyTheme.monoStyle.copyWith(fontSize: 12),
          ),
          const SizedBox(height: FluttyTheme.spacingXs),
          Text(
            'Only variable names are imported. Values remain on your host.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildBinaryDetails(
    BuildContext context, {
    required AcpRegistryAgent agent,
    required List<String> platforms,
    required String? selectedPlatform,
    required AcpRegistryBinaryTarget? target,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isWindowsTarget =
        selectedPlatform != null &&
        isWindowsAcpRegistryPlatformKey(selectedPlatform);
    final installCommand =
        target != null && target.supportsInstallForPlatform(selectedPlatform)
        ? buildAcpRegistryBinaryInstallCommand(
            agent: agent,
            target: target,
            platformKey: selectedPlatform,
          )
        : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Host platform', style: theme.textTheme.labelLarge),
        const SizedBox(height: FluttyTheme.spacingSm),
        Wrap(
          spacing: FluttyTheme.spacingSm,
          runSpacing: FluttyTheme.spacingXs,
          children: [
            for (final platform in platforms)
              ChoiceChip(
                key: ValueKey('acp-registry-platform-$platform'),
                label: Text(platform),
                selected: platform == selectedPlatform,
                onSelected: (_) => _selectPlatform(platform),
              ),
          ],
        ),
        if (target != null) ...[
          const SizedBox(height: FluttyTheme.spacingMd),
          if (target.sha256 != null)
            _InfoCallout(
              icon: Icons.verified_user_outlined,
              color: colorScheme.primary,
              text:
                  'SHA-256 verified archive: '
                  '${target.sha256!.substring(0, 16)}…',
            )
          else
            _InfoCallout(
              icon: Icons.gpp_maybe_outlined,
              color: colorScheme.tertiary,
              text:
                  'This platform entry does not publish a SHA-256 checksum. '
                  'Verify the release archive before running it.',
            ),
          const SizedBox(height: FluttyTheme.spacingMd),
          Text(
            isWindowsTarget
                ? 'Host install command (PowerShell)'
                : 'Host install command',
            style: theme.textTheme.labelLarge,
          ),
          const SizedBox(height: FluttyTheme.spacingXs),
          if (installCommand != null) ...[
            _MonoBox(
              key: const ValueKey('acp-registry-install-command'),
              text: installCommand,
            ),
            const SizedBox(height: FluttyTheme.spacingSm),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                key: const ValueKey('acp-registry-copy-install'),
                onPressed: () => unawaited(_copyInstallCommand(installCommand)),
                icon: Icon(
                  _copiedInstallCommand
                      ? Icons.check
                      : Icons.content_copy_outlined,
                  size: 16,
                ),
                label: Text(
                  _copiedInstallCommand
                      ? 'Copied install command'
                      : 'Copy install command',
                ),
              ),
            ),
          ] else
            Text(
              isWindowsTarget
                  ? 'Archive format is not supported by the automatic '
                        'PowerShell installer. Download from the release '
                        'archive manually and paste the absolute executable '
                        'path below.'
                  : 'Archive format is not supported by the automatic POSIX '
                        'installer. Download from the release archive manually '
                        'and paste the absolute executable path below.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          const SizedBox(height: FluttyTheme.spacingMd),
          TextField(
            key: const ValueKey('acp-registry-binary-path'),
            controller: _binaryPathController,
            onChanged: (_) {
              if (_configureError != null) {
                setState(() => _configureError = null);
              }
            },
            autocorrect: false,
            enableSuggestions: false,
            smartDashesType: SmartDashesType.disabled,
            smartQuotesType: SmartQuotesType.disabled,
            style: FluttyTheme.monoStyle.copyWith(fontSize: 13),
            decoration: InputDecoration(
              labelText: 'Installed executable path',
              hintText: isWindowsTarget
                  ? r'C:\Users\you\AppData\Local\monkeyssh\acp-registry\...'
                  : '/home/you/$acpRegistryBinaryInstallRoot/...',
              helperText:
                  'Run the install command on your host, then paste the '
                  'printed absolute executable path here (do not use ~/...).',
              helperMaxLines: 3,
            ),
          ),
        ],
      ],
    );
  }
}

class _RegistryAgentCard extends StatelessWidget {
  const _RegistryAgentCard({
    required this.agent,
    required this.alreadyAdded,
    required this.onTap,
    super.key,
  });

  final AcpRegistryAgent agent;
  final bool alreadyAdded;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final distribution = agent.distribution;

    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(FluttyTheme.spacingMd),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          agent.name,
                          style: FluttyTheme.monoStyle.copyWith(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${agent.id} · v${agent.version}',
                          style: FluttyTheme.monoStyle.copyWith(
                            fontSize: 12,
                            color: colorScheme.onSurfaceVariant,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  if (alreadyAdded) ...[
                    const SizedBox(width: FluttyTheme.spacingSm),
                    _RegistryPill(
                      icon: Icons.check_circle_outline,
                      label: 'Already added',
                      tint: colorScheme.primary,
                    ),
                  ],
                  const SizedBox(width: FluttyTheme.spacingXs),
                  Icon(
                    Icons.chevron_right,
                    size: 20,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ],
              ),
              if (agent.description.isNotEmpty) ...[
                const SizedBox(height: FluttyTheme.spacingSm),
                Text(
                  agent.description,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
              if (agent.authors.isNotEmpty) ...[
                const SizedBox(height: FluttyTheme.spacingXs),
                Text(
                  agent.authors.join(', '),
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
              const SizedBox(height: FluttyTheme.spacingSm),
              Wrap(
                spacing: FluttyTheme.spacingXs,
                runSpacing: FluttyTheme.spacingXs,
                children: [
                  if (distribution.npx != null)
                    const _RegistryPill(label: 'npx'),
                  if (distribution.uvx != null)
                    const _RegistryPill(label: 'uvx'),
                  if (distribution.binaries.isNotEmpty)
                    const _RegistryPill(label: 'Binary'),
                  if (distribution.hasVerifiedBinary)
                    _RegistryPill(
                      icon: Icons.verified_user_outlined,
                      label: 'SHA-256 verified',
                      tint: colorScheme.primary,
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RegistryPill extends StatelessWidget {
  const _RegistryPill({required this.label, this.icon, this.tint});

  final String label;
  final IconData? icon;
  final Color? tint;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final foreground = tint ?? colorScheme.onSurfaceVariant;
    final borderColor = tint?.withAlpha(110) ?? colorScheme.outlineVariant;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: borderColor),
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: FluttyTheme.spacingSm,
          vertical: 3,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              ExcludeSemantics(child: Icon(icon, size: 13, color: foreground)),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              style: FluttyTheme.monoStyle.copyWith(
                fontSize: 11,
                color: foreground,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MonoBox extends StatelessWidget {
  const _MonoBox({required this.text, super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest,
        border: Border.all(color: colorScheme.outlineVariant),
        borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
      ),
      child: Padding(
        padding: const EdgeInsets.all(FluttyTheme.spacingSm),
        child: SelectableText(
          text,
          style: FluttyTheme.monoStyle.copyWith(fontSize: 12),
        ),
      ),
    );
  }
}

class _InfoCallout extends StatelessWidget {
  const _InfoCallout({
    required this.icon,
    required this.color,
    required this.text,
  });

  final IconData icon;
  final Color color;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: color.withAlpha(120)),
        borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
      ),
      child: Padding(
        padding: const EdgeInsets.all(FluttyTheme.spacingSm),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ExcludeSemantics(child: Icon(icon, size: 18, color: color)),
            const SizedBox(width: FluttyTheme.spacingSm),
            Expanded(child: Text(text, style: theme.textTheme.bodySmall)),
          ],
        ),
      ),
    );
  }
}

String _distributionLabel(AcpRegistryDistributionKind kind) => switch (kind) {
  AcpRegistryDistributionKind.npx => 'npx',
  AcpRegistryDistributionKind.uvx => 'uvx',
  AcpRegistryDistributionKind.binary => 'Binary',
};

List<String> _sortedPlatforms(Map<String, AcpRegistryBinaryTarget> binaries) =>
    binaries.keys.toList()..sort();
