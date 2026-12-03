import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/app_metadata.dart';
import '../../app/routes.dart';
import '../../app/theme.dart';
import '../../domain/models/monetization.dart';
import '../../domain/services/auth_service.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/monetization_service.dart';
import '../../domain/services/push/push_notification_service.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/telemetry_service.dart';
import '../widgets/cursor_block.dart';
import '../widgets/display_fold.dart';
import '../widgets/font_family_picker.dart';
import '../widgets/message_of_the_day.dart';
import '../widgets/premium_badge.dart';
import '../widgets/system_vertical_bar.dart';
import 'settings/settings_agents_section.dart';
import 'settings/settings_appearance_section.dart';
import 'settings/settings_components.dart';
import 'settings/settings_notifications_section.dart';
import 'settings/settings_search.dart';
import 'settings/settings_security_section.dart';
import 'settings/settings_system_sections.dart';
import 'settings/settings_terminal_section.dart';
import 'settings_labels.dart';

/// Settings screen organized as a concise category hub with live summaries and
/// instant search on mobile, a fold-aware two-page spread on foldables, and a
/// master-detail layout on wide screens.
class SettingsScreen extends ConsumerStatefulWidget {
  /// Creates a new [SettingsScreen].
  const SettingsScreen({this.initialCategory, super.key});

  /// Optional category to pre-select on wide or folded two-pane viewports.
  final SettingsCategory? initialCategory;

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  static const double _wideLayoutBreakpoint = 720;

  final _searchController = TextEditingController();
  final _searchFocusNode = FocusNode();
  final _settingsNavigatorKey = GlobalKey<NavigatorState>();
  late SettingsCategory _selectedCategory;
  SettingsCategory? _narrowActiveCategory;
  var _searchQuery = '';

  @override
  void initState() {
    super.initState();
    _selectedCategory = widget.initialCategory ?? SettingsCategory.appearance;
  }

  @override
  void dispose() {
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  void _clearSearch() {
    _searchController.clear();
    setState(() => _searchQuery = '');
  }

  void _selectCategory(SettingsCategory category, {required bool isTwoPane}) {
    if (_searchQuery.isNotEmpty) {
      _searchController.clear();
    }
    _searchFocusNode.unfocus();
    setState(() {
      _searchQuery = '';
      _selectedCategory = category;
      _narrowActiveCategory = category;
    });
  }

  void _handleNarrowPageRemoved(Page<Object?> page) {
    final activeCategory = _narrowActiveCategory;
    if (activeCategory != null &&
        page.key == ValueKey('settings-narrow-${activeCategory.name}')) {
      setState(() => _narrowActiveCategory = null);
    }
  }

  Widget _buildCategoryBody(SettingsCategory category) => switch (category) {
    SettingsCategory.appearance => const AppearanceSettingsBody(),
    SettingsCategory.terminal => const TerminalSettingsBody(),
    SettingsCategory.agents => const AgentsSettingsBody(),
    SettingsCategory.notifications => const NotificationsSettingsBody(),
    SettingsCategory.security => const SecurityPrivacySettingsBody(),
    SettingsCategory.transfer => const TransferSettingsBody(),
    SettingsCategory.diagnostics => const DiagnosticsSettingsBody(),
    SettingsCategory.about => const AboutSettingsBody(),
  };

  Widget _buildDetailHeading(BuildContext context, SettingsCategory category) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
      child: Semantics(
        header: true,
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: category.monoHeader,
                style: FluttyTheme.displayMono(
                  fontSize: 18,
                  color: colorScheme.onSurface,
                ),
              ),
              WidgetSpan(
                alignment: PlaceholderAlignment.middle,
                child: Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: CursorBlock(
                    size: 14,
                    color: colorScheme.primary,
                    blink: false,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDetailPane(
    BuildContext context, {
    required bool isSearching,
    required List<SettingsSearchEntry> searchEntries,
    required bool showHeading,
  }) => Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 680),
      child: isSearching
          ? ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
              children: [
                SettingsSearchResultsView(
                  query: _searchQuery,
                  entries: searchEntries,
                  onSelectCategory: (category) =>
                      _selectCategory(category, isTwoPane: true),
                ),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (showHeading)
                  _buildDetailHeading(context, _selectedCategory),
                Expanded(child: _buildCategoryBody(_selectedCategory)),
              ],
            ),
    ),
  );

  Widget _buildFoldLayout(
    BuildContext context, {
    required DisplayFold fold,
    required List<SettingsSearchEntry> searchEntries,
    required bool isSearching,
    required NavigatorState? parentNavigator,
    required bool canPopParent,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final leadingBackButton = canPopParent
        ? BackButton(onPressed: () => parentNavigator?.maybePop())
        : null;

    if (fold.isVertical) {
      return ColoredBox(
        color: Theme.of(context).scaffoldBackgroundColor,
        child: DisplayFoldSpread(
          fold: fold,
          leading: Scaffold(
            appBar: VerticalBarAppBar(
              AppBar(leading: leadingBackButton, title: const Text('Settings')),
            ),
            body: SafeArea(
              top: false,
              bottom: false,
              right: false,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: colorScheme.surface,
                  border: Border(right: BorderSide(color: colorScheme.outline)),
                ),
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(
                    14,
                    10,
                    14 + displayFoldContentGutter,
                    24,
                  ),
                  children: [
                    _SettingsSearchField(
                      controller: _searchController,
                      focusNode: _searchFocusNode,
                      query: _searchQuery,
                      onChanged: (value) =>
                          setState(() => _searchQuery = value),
                      onClear: _clearSearch,
                    ),
                    const SizedBox(height: 12),
                    const _SubscriptionCard(),
                    _HubCategories(
                      isTwoPane: true,
                      selectedCategory: _selectedCategory,
                      onSelect: (category) =>
                          _selectCategory(category, isTwoPane: true),
                    ),
                  ],
                ),
              ),
            ),
          ),
          trailing: Scaffold(
            appBar: AppBar(
              automaticallyImplyLeading: false,
              title: Text(isSearching ? 'Search' : _selectedCategory.title),
            ),
            body: SafeArea(
              top: false,
              bottom: false,
              left: false,
              child: Padding(
                padding: const EdgeInsets.only(left: displayFoldContentGutter),
                child: _buildDetailPane(
                  context,
                  isSearching: isSearching,
                  searchEntries: searchEntries,
                  showHeading: false,
                ),
              ),
            ),
          ),
        ),
      );
    }

    // Horizontal fold (propped-up posture): keep search and hub on the top page
    // (visible even when the keyboard covers the bottom page) and the selected
    // category detail on the bottom page.
    return ColoredBox(
      color: Theme.of(context).scaffoldBackgroundColor,
      child: DisplayFoldSpread(
        fold: fold,
        leading: Scaffold(
          appBar: VerticalBarAppBar(
            AppBar(leading: leadingBackButton, title: const Text('Settings')),
          ),
          body: SafeArea(
            top: false,
            bottom: false,
            child: ListView(
              padding: const EdgeInsets.fromLTRB(
                16,
                8,
                16,
                16 + displayFoldContentGutter,
              ),
              children: [
                _SettingsSearchField(
                  controller: _searchController,
                  focusNode: _searchFocusNode,
                  query: _searchQuery,
                  onChanged: (value) => setState(() => _searchQuery = value),
                  onClear: _clearSearch,
                ),
                if (isSearching)
                  SettingsSearchResultsView(
                    query: _searchQuery,
                    entries: searchEntries,
                    onSelectCategory: (category) =>
                        _selectCategory(category, isTwoPane: true),
                  )
                else ...[
                  const SizedBox(height: 12),
                  const _SubscriptionCard(),
                  _HubCategories(
                    isTwoPane: true,
                    selectedCategory: _selectedCategory,
                    onSelect: (category) =>
                        _selectCategory(category, isTwoPane: true),
                  ),
                ],
              ],
            ),
          ),
        ),
        trailing: Scaffold(
          appBar: AppBar(
            automaticallyImplyLeading: false,
            title: Text(_selectedCategory.title),
          ),
          body: SafeArea(
            top: false,
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.only(top: displayFoldContentGutter),
              child: _buildDetailPane(
                context,
                isSearching: false,
                searchEntries: searchEntries,
                showHeading: false,
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pushAvailable = ref.watch(pushNotificationsAvailableProvider);
    final searchEntries = buildSettingsSearchIndex(
      pushAvailable: pushAvailable,
    );
    final isSearching = _searchQuery.trim().isNotEmpty;
    final fold = resolveDisplayFold(MediaQuery.of(context));
    final parentNavigator = Navigator.maybeOf(context);
    final canPopParent = parentNavigator?.canPop() ?? false;
    final hasBackDispatcher =
        Router.maybeOf(context)?.backButtonDispatcher != null;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isTwoPane =
            fold != null || constraints.maxWidth >= _wideLayoutBreakpoint;
        final activeCategory = _narrowActiveCategory;

        Widget buildRootPage() {
          if (fold != null) {
            return _buildFoldLayout(
              context,
              fold: fold,
              searchEntries: searchEntries,
              isSearching: isSearching,
              parentNavigator: parentNavigator,
              canPopParent: canPopParent,
            );
          }

          if (!isTwoPane) {
            return Scaffold(
              appBar: VerticalBarAppBar(
                AppBar(
                  leading: canPopParent
                      ? BackButton(onPressed: () => parentNavigator?.maybePop())
                      : null,
                  title: const Text('Settings'),
                ),
              ),
              body: SafeArea(
                top: false,
                bottom: false,
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                  children: [
                    _SettingsSearchField(
                      controller: _searchController,
                      focusNode: _searchFocusNode,
                      query: _searchQuery,
                      onChanged: (value) =>
                          setState(() => _searchQuery = value),
                      onClear: _clearSearch,
                    ),
                    if (isSearching)
                      SettingsSearchResultsView(
                        query: _searchQuery,
                        entries: searchEntries,
                        onSelectCategory: (category) =>
                            _selectCategory(category, isTwoPane: false),
                      )
                    else ...[
                      const SizedBox(height: 14),
                      const _SubscriptionCard(),
                      _HubCategories(
                        isTwoPane: false,
                        selectedCategory: _selectedCategory,
                        onSelect: (category) =>
                            _selectCategory(category, isTwoPane: false),
                      ),
                      const SizedBox(height: 8),
                      const MessageOfTheDay(),
                    ],
                  ],
                ),
              ),
            );
          }

          final colorScheme = Theme.of(context).colorScheme;
          return Scaffold(
            appBar: VerticalBarAppBar(
              AppBar(
                leading: canPopParent
                    ? BackButton(onPressed: () => parentNavigator?.maybePop())
                    : null,
                title: const Text('Settings'),
              ),
            ),
            body: SafeArea(
              top: false,
              bottom: false,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    width: 312,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: colorScheme.surface,
                        border: Border(
                          right: BorderSide(color: colorScheme.outline),
                        ),
                      ),
                      child: ListView(
                        padding: const EdgeInsets.fromLTRB(14, 10, 14, 24),
                        children: [
                          _SettingsSearchField(
                            controller: _searchController,
                            focusNode: _searchFocusNode,
                            query: _searchQuery,
                            onChanged: (value) =>
                                setState(() => _searchQuery = value),
                            onClear: _clearSearch,
                          ),
                          const SizedBox(height: 12),
                          const _SubscriptionCard(),
                          _HubCategories(
                            isTwoPane: true,
                            selectedCategory: _selectedCategory,
                            onSelect: (category) =>
                                _selectCategory(category, isTwoPane: true),
                          ),
                        ],
                      ),
                    ),
                  ),
                  Expanded(
                    child: _buildDetailPane(
                      context,
                      isSearching: isSearching,
                      searchEntries: searchEntries,
                      showHeading: true,
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        // Keep one Navigator mounted across narrow, wide, and fold layouts so
        // standalone screens pushed onto it (such as Custom agents and MCP
        // servers) keep their state and UnsavedChangesGuard across resizes.
        final navigator = Navigator(
          key: _settingsNavigatorKey,
          onDidRemovePage: _handleNarrowPageRemoved,
          pages: [
            MaterialPage<void>(
              key: const ValueKey('settings-root'),
              child: buildRootPage(),
            ),
            if (!isTwoPane && activeCategory != null)
              MaterialPage<void>(
                key: ValueKey('settings-narrow-${activeCategory.name}'),
                child: Scaffold(
                  appBar: VerticalBarAppBar(
                    AppBar(title: Text(activeCategory.title)),
                  ),
                  body: SafeArea(
                    top: false,
                    bottom: false,
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 680),
                        child: _buildCategoryBody(activeCategory),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );

        if (!hasBackDispatcher) {
          return navigator;
        }
        return BackButtonListener(
          onBackButtonPressed: () async {
            if (!(ModalRoute.of(context)?.isCurrent ?? true)) {
              return false;
            }
            final nav = _settingsNavigatorKey.currentState;
            if (nav != null && nav.canPop()) {
              return nav.maybePop();
            }
            return false;
          },
          child: navigator,
        );
      },
    );
  }
}

class _SettingsSearchField extends StatelessWidget {
  const _SettingsSearchField({
    required this.controller,
    required this.focusNode,
    required this.query,
    required this.onChanged,
    required this.onClear,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String query;
  final ValueChanged<String> onChanged;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final secondary = settingsSecondaryColor(context);
    return TextField(
      key: const ValueKey('settings-search-field'),
      controller: controller,
      focusNode: focusNode,
      onChanged: onChanged,
      textInputAction: TextInputAction.search,
      decoration: InputDecoration(
        hintText: 'Search settings…',
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 12,
        ),
        prefixIcon: Icon(Icons.search_rounded, size: 20, color: secondary),
        suffixIcon: query.isEmpty
            ? null
            : IconButton(
                key: const ValueKey('settings-search-clear'),
                tooltip: 'Clear search',
                icon: Icon(Icons.close_rounded, size: 18, color: secondary),
                onPressed: onClear,
              ),
      ),
    );
  }
}

class _SubscriptionCard extends ConsumerWidget {
  const _SubscriptionCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state =
        ref.watch(monetizationStateProvider).asData?.value ??
        ref.read(monetizationServiceProvider).currentState;

    return SettingsGroupCard(
      children: [
        SettingsHubTile(
          key: const ValueKey('settings-subscription-card'),
          icon: state.isProUnlocked
              ? Icons.workspace_premium_rounded
              : Icons.workspace_premium_outlined,
          title: 'MonkeySSH Pro',
          summary: settingsSubscriptionLabel(state),
          summaryMaxLines: 2,
          accentIcon: true,
          trailing: state.isProUnlocked
              ? PremiumBadge(
                  label: state.isLifetimeUnlocked ? 'Lifetime' : 'Active',
                )
              : const PremiumBadge(),
          onTap: () => context.pushNamed(Routes.upgrade),
        ),
      ],
    );
  }
}

class _HubCategories extends ConsumerWidget {
  const _HubCategories({
    required this.isTwoPane,
    required this.selectedCategory,
    required this.onSelect,
  });

  final bool isTwoPane;
  final SettingsCategory selectedCategory;
  final ValueChanged<SettingsCategory> onSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(themeModeNotifierProvider);
    final fontFamily = ref.watch(fontFamilyNotifierProvider);
    final fontSize = ref.watch(fontSizeNotifierProvider);
    final wakeLock = ref.watch(terminalWakeLockNotifierProvider);
    final pathLinks = ref.watch(terminalPathLinksNotifierProvider);
    final sharedClipboard = ref.watch(sharedClipboardNotifierProvider);
    final agentWindowMode = ref.watch(
      agentWindowModePreferenceNotifierProvider,
    );
    final handoffEnabled = ref.watch(acpAgentHandoffNotifierProvider);
    final bellSound = ref.watch(bellSoundNotifierProvider);
    final desktopNotifications = ref.watch(
      terminalNotificationsNotifierProvider,
    );
    final pushAvailable = ref.watch(pushNotificationsAvailableProvider);
    final pushEnabled =
        pushAvailable && ref.watch(pushNotificationControllerProvider).enabled;
    final authState = ref.watch(authStateProvider);
    final telemetryService = ref.watch(telemetryServiceProvider);
    final telemetryEnabled = ref.watch(telemetryCollectionNotifierProvider);
    final monetizationState =
        ref.watch(monetizationStateProvider).asData?.value ??
        ref.read(monetizationServiceProvider).currentState;
    final hasTransferAccess = monetizationState.allowsFeature(
      MonetizationFeature.migrationImportExport,
    );
    final appMetadata = ref.watch(appMetadataProvider);

    Widget buildCategoryTile(
      SettingsCategory category, {
      required String summary,
      bool summaryMono = false,
      Widget? trailing,
    }) => SettingsHubTile(
      key: category.hubKey,
      icon: category.icon,
      title: category.title,
      summary: summary,
      summaryMono: summaryMono,
      trailing: trailing,
      showChevron: !isTwoPane,
      selected: isTwoPane && selectedCategory == category,
      onTap: () => onSelect(category),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SettingsSectionHeader(title: 'workspace'),
        SettingsGroupCard(
          dividerIndent: 64,
          children: [
            buildCategoryTile(
              SettingsCategory.appearance,
              summary: settingsAppearanceSummary(
                themeMode: themeMode,
                fontLabel: fontFamilyLabel(fontFamily),
                fontSize: fontSize,
              ),
              trailing: isTwoPane ? null : const AppearanceHubPaletteDots(),
            ),
            buildCategoryTile(
              SettingsCategory.terminal,
              summary: settingsTerminalSummary(
                wakeLock: wakeLock,
                pathLinks: pathLinks,
                sharedClipboard: sharedClipboard,
              ),
            ),
            buildCategoryTile(
              SettingsCategory.agents,
              summary: settingsAgentsSummary(
                windowMode: agentWindowMode,
                handoffEnabled: handoffEnabled,
              ),
            ),
            buildCategoryTile(
              SettingsCategory.notifications,
              summary: settingsNotificationsSummary(
                bellSound: bellSound,
                desktopNotifications: desktopNotifications,
                pushAvailable: pushAvailable,
                pushEnabled: pushEnabled,
              ),
            ),
          ],
        ),
        const SettingsSectionHeader(title: 'security & data'),
        SettingsGroupCard(
          dividerIndent: 64,
          children: [
            buildCategoryTile(
              SettingsCategory.security,
              summary: settingsSecuritySummary(
                authState: authState,
                telemetryAvailable: telemetryService.isAvailable,
                telemetryEnabled: telemetryEnabled,
              ),
            ),
            buildCategoryTile(
              SettingsCategory.transfer,
              summary: 'Encrypted .monkeysshx file',
              trailing: hasTransferAccess || isTwoPane
                  ? null
                  : const PremiumBadge(),
            ),
          ],
        ),
        const SettingsSectionHeader(title: 'system'),
        SettingsGroupCard(
          dividerIndent: 64,
          children: [
            if (isDiagnosticsLoggingEnabled)
              _DiagnosticsHubTile(
                isTwoPane: isTwoPane,
                selected:
                    isTwoPane &&
                    selectedCategory == SettingsCategory.diagnostics,
                onTap: () => onSelect(SettingsCategory.diagnostics),
              ),
            buildCategoryTile(
              SettingsCategory.about,
              summary: settingsVersionLabel(appMetadata),
              summaryMono: true,
            ),
          ],
        ),
      ],
    );
  }
}

class _DiagnosticsHubTile extends ConsumerStatefulWidget {
  const _DiagnosticsHubTile({
    required this.isTwoPane,
    required this.selected,
    required this.onTap,
  });

  final bool isTwoPane;
  final bool selected;
  final VoidCallback onTap;

  @override
  ConsumerState<_DiagnosticsHubTile> createState() =>
      _DiagnosticsHubTileState();
}

class _DiagnosticsHubTileState extends ConsumerState<_DiagnosticsHubTile> {
  late final DiagnosticsLogService _diagnosticsLog;

  @override
  void initState() {
    super.initState();
    _diagnosticsLog = ref.read(diagnosticsLogServiceProvider)
      ..addListener(_handleChanged);
  }

  @override
  void dispose() {
    _diagnosticsLog.removeListener(_handleChanged);
    super.dispose();
  }

  void _handleChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final count = _diagnosticsLog.entryCount;
    return SettingsHubTile(
      key: SettingsCategory.diagnostics.hubKey,
      icon: SettingsCategory.diagnostics.icon,
      title: SettingsCategory.diagnostics.title,
      summary: count == 0
          ? 'No events recorded'
          : '$count sanitized event${count == 1 ? '' : 's'} ready',
      showChevron: !widget.isTwoPane,
      selected: widget.selected,
      onTap: widget.onTap,
    );
  }
}
