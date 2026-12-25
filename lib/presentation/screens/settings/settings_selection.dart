// ignore_for_file: public_member_api_docs

import 'package:material_ui/material_ui.dart';

/// A stable destination shared by the search index and its actual control.
/// Keep it independent of the visible label, which can change with app state.
enum SettingsControl {
  theme,
  terminalPalette,
  lightTheme,
  darkTheme,
  fontFamily,
  fontSize,
  cursor,
  keepAwake,
  autoReconnectOpenHosts,
  confirmClose,
  shellCompletions,
  battery,
  paths,
  underlinePaths,
  htmlPreview,
  openLinks,
  copyClipboard,
  readClipboard,
  tapKeyboard,
  shortcuts,
  agentMode,
  agentUpdates,
  chatEnterSends,
  customAgents,
  mcpServers,
  bell,
  desktopNotifications,

  /// Per-host presets, mute and individual alerts.
  hostAlerts,
  push,
  sendTest,
  appLock,
  biometric,
  autoLock,
  privacyCover,
  analytics,
  nearbySync,
  exportData,
  importData,
  diagnostics,
  about,
}

/// Associates a search target with an existing row, preserving its key.
extension SettingsAnchor on Widget {
  /// Reveals the matching control without activating it.
  Widget forSetting(SettingsControl control) => Builder(
    builder: (context) {
      if (SettingsSelection.of(context) != control) return this;
      return _SearchMatch(key: ValueKey(control), child: this);
    },
  );
}

/// The selected search result in one Settings pane, if any.
class SettingsSelection extends InheritedWidget {
  /// Creates a selection scope.
  const SettingsSelection({
    required this.target,
    required super.child,
    super.key,
  });

  /// The user's current destination.
  final SettingsControl? target;

  /// Looks up the destination in the current pane.
  static SettingsControl? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SettingsSelection>()?.target;

  @override
  bool updateShouldNotify(SettingsSelection oldWidget) =>
      target != oldWidget.target;
}

/// Settings sections are normally lazy. When jumping to a result, build
/// all groups in this single category so even the last control has a position.
class SettingsDetailList extends StatelessWidget {
  /// Creates a vertically scrollable category.
  const SettingsDetailList({
    required this.padding,
    required this.children,
    super.key,
  });

  /// Insets for the category.
  final EdgeInsets padding;

  /// Groups in display order.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final insets = padding.add(
      EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom),
    );
    return SettingsSelection.of(context) == null
        ? ListView(padding: insets, children: children)
        : SingleChildScrollView(
            padding: insets,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children,
            ),
          );
  }
}

class _SearchMatch extends StatefulWidget {
  const _SearchMatch({required this.child, super.key});
  final Widget child;
  @override
  State<_SearchMatch> createState() => _SearchMatchState();
}

class _SearchMatchState extends State<_SearchMatch> {
  final _focus = FocusNode(skipTraversal: true);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !(ModalRoute.isCurrentOf(context) ?? true)) return;
      _focus.requestFocus();
      Scrollable.ensureVisible(context, alignment: .28);
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: _focus,
    child: TweenAnimationBuilder<double>(
      tween: Tween(begin: 1, end: 0),
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 1800),
      curve: const Interval(.5, 1, curve: Curves.easeOut),
      builder: (context, amount, child) => Ink(
        color: Theme.of(context).colorScheme.primary
            .withValues(alpha: .14 * amount),
        child: child,
      ),
      child: widget.child,
    ),
  );
}
