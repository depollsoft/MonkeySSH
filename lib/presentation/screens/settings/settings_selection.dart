import 'package:material_ui/material_ui.dart';

import '../../../app/theme.dart';
import '../../../domain/models/terminal_theme.dart'
    show contrastRatio, legibleColor;

/// A stable destination shared by the search index and its actual control.
/// Keep it independent of the visible label, which can change with app state.
enum SettingsControl {
  /// Theme.
  theme,

  /// Use terminal themes for app.
  terminalPalette,

  /// Light mode theme.
  lightTheme,

  /// Dark mode theme.
  darkTheme,

  /// Font family.
  fontFamily,

  /// Font size.
  fontSize,

  /// Cursor style.
  cursor,

  /// Keep screen awake.
  keepAwake,

  /// Confirm before closing mux windows.
  confirmClose,

  /// Shell completion popups.
  shellCompletions,

  /// Battery optimization.
  battery,

  /// Clickable file paths.
  paths,

  /// Path link underlines.
  underlinePaths,

  /// Preview HTML by default.
  htmlPreview,

  /// Open forwarded links in app.
  openLinks,

  /// Remote can update clipboard.
  copyClipboard,

  /// Remote can read clipboard.
  readClipboard,

  /// Tap to show keyboard.
  tapKeyboard,

  /// Keyboard shortcuts.
  shortcuts,

  /// Agent window mode.
  agentMode,

  /// Agent update indicators.
  agentUpdates,

  /// Custom agents.
  customAgents,

  /// MCP servers.
  mcpServers,

  /// Bell sound.
  bell,

  /// Desktop notifications.
  desktopNotifications,

  /// Show agent activity on iOS.
  agentActivity,

  /// Notify me when the app is closed.
  push,

  /// Send test notification.
  sendTest,

  /// App lock & PIN.
  appLock,

  /// Biometric authentication.
  biometric,

  /// Auto-lock timeout.
  autoLock,

  /// Share analytics and crash reports.
  analytics,

  /// Export app data.
  exportData,

  /// Import app data.
  importData,

  /// Diagnostics log.
  diagnostics,

  /// App version & licenses.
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
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final tint = colors.primary.withValues(alpha: .14);
    final highlighted = Color.alphaBlend(tint, colors.surfaceContainerHighest);
    // A bright terminal accent can wash out the row's secondary text.
    // In that case mark the match without changing its background.
    final outline = contrastRatio(colors.onSurfaceVariant, highlighted) < 4.5
        ? legibleColor(
            colors.primary,
            background: colors.surfaceContainerHighest,
            minimumContrast: 3,
          )
        : null;
    return Focus(
      focusNode: _focus,
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: 1, end: 0),
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 1800),
        curve: const Interval(.5, 1, curve: Curves.easeOut),
        builder: (context, amount, child) => outline != null
            ? DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: BoxDecoration(
                  border: Border.all(color: outline.withValues(alpha: amount)),
                  borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
                ),
                child: child,
              )
            : Ink(
                color: tint.withValues(alpha: tint.a * amount),
                child: child,
              ),
        child: widget.child,
      ),
    );
  }
}
