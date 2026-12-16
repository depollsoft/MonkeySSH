import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_session_state.dart' as session;
import '../../domain/models/acp_updates.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import 'acp_chat_typography.dart';
import 'acp_floating_surface.dart';
import 'adaptive_button_row.dart';
import 'terminal_menu_style.dart';

/// A user-decision surface abstracting both the session-manager permission
/// requests and the client-capability service's pending permissions/writes.
sealed class AcpPermissionPrompt {
  const AcpPermissionPrompt();

  /// Reconnect-stable identifier used to key the surface and dedupe actions.
  String get stableKey;

  /// A short, content-free title.
  String get title;

  /// What a screen reader announces for the prompt.
  String get semanticsLabel => title;
}

/// A pending tool-call permission with the agent's exact selectable options.
final class AcpToolPermissionPrompt extends AcpPermissionPrompt {
  /// Creates a tool permission prompt.
  const AcpToolPermissionPrompt({
    required this.stableKey,
    required this.title,
    required this.options,
    required this.onSelect,
    required this.onCancel,
    this.description,
    this.toolLine,
    this.contextLine,
    this.fullContextLine,
    this.locationLine,
    this.isInteraction = false,
  });

  @override
  final String stableKey;

  /// The headline: the reason the agent gave for the tool call, or
  /// `Allow <tool title>?` when it gave none (or the question text when
  /// [isInteraction] is true).
  @override
  final String title;

  /// Optional description carried by ACP v2 permission requests or
  /// user-input interaction questions.
  final String? description;

  /// The tool title (often the command itself) under a reason headline, at
  /// full contrast so the user sees what runs, not only why.
  final String? toolLine;

  /// A short safe tool/path context line.
  final String? contextLine;

  /// Unabridged command or path revealed when the user expands the prompt.
  final String? fullContextLine;

  /// Optional host and working-directory context (e.g. `mac-studio · …/app`).
  final String? locationLine;

  /// Whether this prompt is an `interaction_*` single-choice user question
  /// rather than a tool approval.
  final bool isInteraction;

  @override
  String get semanticsLabel =>
      [title, ?description, ?locationLine, ?toolLine, ?contextLine].join(', ');

  /// The exact options offered by the agent.
  final List<AcpPermissionOption> options;

  /// Answers with an exact agent option id.
  final Future<void> Function(String optionId) onSelect;

  /// Cancels the request without selecting an option.
  final Future<void> Function() onCancel;
}

/// A pending file write awaiting explicit local approval.
///
/// Only content-free metadata (a file name and byte count) is surfaced by
/// default; the write body is revealed only on explicit request and is never
/// logged.
final class AcpWritePermissionPrompt extends AcpPermissionPrompt {
  /// Creates a write permission prompt.
  const AcpWritePermissionPrompt({
    required this.stableKey,
    required this.fileName,
    required this.contentBytes,
    required this.onApprove,
    required this.onReject,
    this.fullPath,
    this.locationLine,
    this.owner,
    this.revealContent,
  });

  @override
  final String stableKey;

  /// Child agent requesting this write.
  final String? owner;

  /// Basename of the target path, shown as metadata only.
  final String fileName;

  /// Complete destination shown on the unlocked review card.
  final String? fullPath;

  /// Host and working directory when known for this request.
  final String? locationLine;

  /// Size of the write body in bytes.
  final int contentBytes;

  /// Approves and performs the write.
  final Future<void> Function() onApprove;

  /// Refuses the write.
  final Future<void> Function() onReject;

  /// Returns the write body for explicit, on-demand review only.
  final String Function()? revealContent;

  @override
  String get title =>
      [if (owner != null) owner, 'Write to $fileName'].join(' · ');
}

/// Longest tool title shown in a permission prompt.
const kAcpPermissionTitleMaxCharacters = 120;

/// Puts an agent-supplied tool title on one bounded line, so a long or
/// multi-line title cannot crowd out or imitate the approval controls.
String? acpPermissionTitleText(String? value) {
  final collapsed = value?.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (collapsed == null || collapsed.isEmpty) return null;
  final runes = collapsed.runes;
  if (runes.length <= kAcpPermissionTitleMaxCharacters) return collapsed;
  return '${String.fromCharCodes(runes.take(kAcpPermissionTitleMaxCharacters - 1))}…';
}

/// Builds a tool permission prompt from a session-manager pending permission.
///
/// The title the agent put in the permission request wins over [toolTitle]
/// (the timeline's title for the same tool call), and the request's subject
/// (the command or path being acted on) becomes the context line. A [reason]
/// (the tool call's description) is the headline when there is one, and the
/// title moves to a line of its own under it.
AcpToolPermissionPrompt acpToolPromptFromSession(
  session.AcpPendingPermission pending, {
  required Future<void> Function(String optionId) onSelect,
  required Future<void> Function() onCancel,
  String? toolTitle,
  String? reason,
  String? owner,
  String? locationLine,
}) {
  String? nonEmpty(String? value) {
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  final title =
      acpPermissionTitleText(pending.title) ??
      acpPermissionTitleText(toolTitle);
  final why = acpPermissionTitleText(reason);
  final description = nonEmpty(pending.description);
  if (pending.isInteraction) {
    final questionTitle = title ?? why ?? 'Choose an option';
    final promptDescription =
        description ?? (why != null && why != questionTitle ? why : null);
    return AcpToolPermissionPrompt(
      stableKey: 'session:${pending.sessionId}:${pending.requestKey}',
      title: [?owner, questionTitle].join(' · '),
      description: promptDescription,
      locationLine: nonEmpty(locationLine),
      options: pending.options,
      onSelect: onSelect,
      onCancel: onCancel,
      isInteraction: true,
    );
  }
  final headline = why != null && why != title
      ? why
      : title == null
      ? 'Allow this tool action?'
      : 'Allow $title?';
  final toolLine = why != null && why != title ? title : null;
  final subject = nonEmpty(pending.subject);
  final fullSubject = nonEmpty(pending.fullSubject);
  return AcpToolPermissionPrompt(
    stableKey: 'session:${pending.sessionId}:${pending.requestKey}',
    title: [?owner, headline].join(' · '),
    description:
        description != null &&
            description != headline &&
            description != toolLine
        ? description
        : null,
    toolLine: toolLine,
    contextLine: subject != null && subject != title ? subject : null,
    // Keep the unabridged command independently of title deduplication so
    // providers that echo the command in the title remain inspectable when
    // ellipsized on narrow viewports or at large text sizes.
    fullContextLine: fullSubject,
    locationLine: nonEmpty(locationLine),
    options: pending.options,
    onSelect: onSelect,
    onCancel: onCancel,
  );
}

/// Renders pending [AcpPermissionPrompt]s as an anchored action surface.
///
/// Each prompt is keyed by its reconnect-stable key so it stays put across
/// reconnects, and once an action is started for a prompt the surface disables
/// that prompt's controls to prevent duplicate resolution.
class AcpPermissionSurface extends StatefulWidget {
  /// Creates a permission surface.
  const AcpPermissionSurface({
    required this.prompts,
    this.anchorKey,
    this.reviewKey,
    this.onMenuOpened,
    super.key,
  });

  /// On a notification tap, show the actual subject before the decision.
  final String? reviewKey;

  /// Optional scroll anchor for a decision selected in the activity list.
  final Key? Function(String)? anchorKey;

  /// When supplied, the enclosing chat handles Back for the open menu
  /// before dismissing its other controls.
  final ValueChanged<MenuController>? onMenuOpened;

  /// The prompts awaiting a decision.
  final List<AcpPermissionPrompt> prompts;

  @override
  State<AcpPermissionSurface> createState() => _AcpPermissionSurfaceState();
}

class _AcpPermissionSurfaceState extends State<AcpPermissionSurface> {
  final Set<String> _resolving = <String>{};

  Future<void> _resolve(String key, Future<void> Function() action) async {
    if (_resolving.contains(key)) {
      return;
    }
    setState(() => _resolving.add(key));
    try {
      try {
        await action();
        // AcpSessionManager reports a request whose session was replaced or
        // ended between the frame and the tap as a StateError; that is the
        // one failure this surface absorbs. Anything else keeps its normal
        // error path.
        // ignore: avoid_catching_errors
      } on StateError {
        if (mounted) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            const SnackBar(
              content: Text('The agent is no longer waiting for this request.'),
            ),
          );
        }
        return;
      }
      await HapticFeedback.selectionClick();
    } finally {
      if (mounted) {
        setState(() => _resolving.remove(key));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.prompts.isEmpty) {
      return const SizedBox.shrink();
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final prompt in widget.prompts)
          Padding(
            key: ValueKey(prompt.stableKey),
            padding: const EdgeInsets.only(bottom: FluttyTheme.spacingSm),
            child: _PermissionCard(
              key: widget.anchorKey?.call(prompt.stableKey),
              prompt: prompt,
              reviewing: widget.reviewKey == prompt.stableKey,
              busy: _resolving.contains(prompt.stableKey),
              onMenuOpened: widget.onMenuOpened,
              onResolve: (action) => _resolve(prompt.stableKey, action),
            ),
          ),
      ],
    );
  }
}

class _PermissionCard extends StatefulWidget {
  const _PermissionCard({
    super.key,
    required this.prompt,
    required this.reviewing,
    required this.busy,
    required this.onMenuOpened,
    required this.onResolve,
  });

  final AcpPermissionPrompt prompt;
  final bool reviewing;
  final bool busy;
  final ValueChanged<MenuController>? onMenuOpened;
  final void Function(Future<void> Function() action) onResolve;

  @override
  State<_PermissionCard> createState() => _PermissionCardState();
}

class _PermissionCardState extends State<_PermissionCard> {
  var _expandedContext = false;
  late final _moreMenu = MenuController();

  AcpPermissionPrompt get prompt => widget.prompt;
  bool get busy => widget.busy;
  void Function(Future<void> Function() action) get onResolve =>
      widget.onResolve;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    liveRegion: true,
    label: prompt.semanticsLabel,
    child: AcpFloatingSurface(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: switch (prompt) {
          AcpToolPermissionPrompt(isInteraction: true) => _buildInteraction(
            context,
            prompt as AcpToolPermissionPrompt,
          ),
          AcpToolPermissionPrompt() => _buildTool(
            context,
            prompt as AcpToolPermissionPrompt,
          ),
          AcpWritePermissionPrompt() => _buildWrite(
            context,
            prompt as AcpWritePermissionPrompt,
          ),
        },
      ),
    ),
  );

  /// Splits permission options into one-time primary actions (at most one
  /// allow-once and one reject-once) and overflow actions (persistent rules
  /// such as Always allow / Always reject, plus any extra options).
  ///
  /// When a provider omits both `allow_once` and `reject_once`, promotes up to
  /// two options into the primary row so actions are never buried behind More.
  static (List<AcpPermissionOption>, List<AcpPermissionOption>) _splitOptions(
    List<AcpPermissionOption> options,
  ) {
    AcpPermissionOption? allowOnce;
    AcpPermissionOption? rejectOnce;
    final overflow = <AcpPermissionOption>[];
    for (final option in options) {
      if (allowOnce == null &&
          option.kind == AcpPermissionOptionKind.allowOnce) {
        allowOnce = option;
      } else if (rejectOnce == null &&
          option.kind == AcpPermissionOptionKind.rejectOnce) {
        rejectOnce = option;
      } else {
        overflow.add(option);
      }
    }
    final primary = <AcpPermissionOption>[?allowOnce, ?rejectOnce];
    if (primary.isEmpty && overflow.isNotEmpty) {
      final promotedCount = overflow.length < 2 ? overflow.length : 2;
      primary.addAll(overflow.take(promotedCount));
      overflow.removeRange(0, promotedCount);
    }
    return (primary, overflow);
  }

  static bool _exceedsMaxLines(
    String text, {
    required TextStyle? style,
    required int maxLines,
    required double maxWidth,
    required TextScaler textScaler,
    required TextDirection textDirection,
  }) {
    if (maxWidth <= 0 || !maxWidth.isFinite) return false;
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: maxLines,
      textDirection: textDirection,
      textScaler: textScaler,
    )..layout(maxWidth: maxWidth);
    final exceeded = painter.didExceedMaxLines;
    painter.dispose();
    return exceeded;
  }

  Widget _buildTool(BuildContext context, AcpToolPermissionPrompt prompt) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final iconColor = legibleColor(
      scheme.onErrorContainer,
      background: resolveAcpFloatingSurfaceColor(scheme),
      minimumContrast: 3,
    );
    final titleStyle = theme.textTheme.titleMedium?.copyWith(
      fontWeight: FontWeight.w600,
    );
    final previewStyle = mono.copyWith(
      color: widget.reviewing ? scheme.onSurface : scheme.onSurfaceVariant,
      fontSize: widget.reviewing ? 13 : 12,
    );
    final toolLineStyle = mono.copyWith(
      color: scheme.onSurface,
      fontSize: 12.5,
    );
    final (primaryOptions, overflowOptions) = _splitOptions(prompt.options);

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth;
        final textScaler = MediaQuery.textScalerOf(context);
        final textDirection = Directionality.of(context);
        final previewText = widget.reviewing
            ? prompt.fullContextLine ?? prompt.contextLine
            : prompt.contextLine;
        final fullText = prompt.fullContextLine ?? previewText;
        final bool canExpand;
        if (previewText != null) {
          canExpand =
              (fullText != null && fullText != previewText) ||
              previewText.contains('\n') ||
              _exceedsMaxLines(
                previewText,
                style: previewStyle,
                maxLines: 2,
                maxWidth: maxWidth,
                textScaler: textScaler,
                textDirection: textDirection,
              );
        } else if (fullText != null) {
          final displayedTool = prompt.toolLine;
          canExpand =
              fullText.contains('\n') ||
              (displayedTool != null
                  ? fullText != displayedTool ||
                        _exceedsMaxLines(
                          displayedTool,
                          style: toolLineStyle,
                          maxLines: 3,
                          maxWidth: maxWidth,
                          textScaler: textScaler,
                          textDirection: textDirection,
                        )
                  : fullText.length > kAcpPermissionTitleMaxCharacters ||
                        _exceedsMaxLines(
                          prompt.title,
                          style: titleStyle,
                          maxLines: 3,
                          maxWidth: maxWidth - 28,
                          textScaler: textScaler,
                          textDirection: textDirection,
                        ));
        } else {
          canExpand = false;
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(Icons.shield_outlined, size: 20, color: iconColor),
                const SizedBox(width: FluttyTheme.spacingSm),
                Expanded(
                  child: Text(
                    prompt.title,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: titleStyle,
                  ),
                ),
              ],
            ),
            if (prompt.locationLine case final location?) ...[
              const SizedBox(height: 6),
              Text(
                location,
                maxLines: widget.reviewing ? null : 2,
                overflow: widget.reviewing
                    ? TextOverflow.visible
                    : TextOverflow.ellipsis,
                style: mono.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontSize: 12.5,
                ),
              ),
            ],
            if (prompt.description case final description?) ...[
              const SizedBox(height: FluttyTheme.spacingXs),
              Text(
                description,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
            if (prompt.toolLine case final toolLine?) ...[
              const SizedBox(height: FluttyTheme.spacingXs),
              Text(
                toolLine,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: toolLineStyle,
              ),
            ],
            if (previewText != null ||
                (_expandedContext && fullText != null)) ...[
              const SizedBox(height: FluttyTheme.spacingXs),
              if (_expandedContext && fullText != null)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 160),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      fullText,
                      style: mono.copyWith(
                        color: scheme.onSurface,
                        fontSize: 12,
                      ),
                    ),
                  ),
                )
              else if (previewText != null)
                Text(
                  previewText,
                  maxLines: widget.reviewing ? null : 2,
                  overflow: widget.reviewing
                      ? TextOverflow.visible
                      : TextOverflow.ellipsis,
                  style: previewStyle,
                ),
            ],
            if (widget.reviewing &&
                primaryOptions.any(
                  (o) => o.kind == AcpPermissionOptionKind.allowOnce,
                ))
              Padding(
                padding: const EdgeInsets.only(top: FluttyTheme.spacingSm),
                child: Text(
                  'Allow once applies only to this request.',
                  style: theme.textTheme.bodySmall,
                ),
              ),
            if (!widget.reviewing && canExpand && fullText != null)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 2,
                    ),
                    minimumSize: const Size(44, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () =>
                      setState(() => _expandedContext = !_expandedContext),
                  child: Text(
                    _expandedContext
                        ? 'Hide full command'
                        : 'Show full command',
                  ),
                ),
              ),
            const SizedBox(height: 12),
            // Keep the actual provider labels, with room for a safe tap
            // between actions. Never truncate a permission decision.
            Row(
              children: [
                if (primaryOptions.isNotEmpty)
                  Expanded(
                    child: AdaptiveButtonRow(
                      children: [
                        for (final option in primaryOptions)
                          _optionButton(
                            context,
                            option: option,
                            onPressed: busy
                                ? null
                                : () => onResolve(
                                    () => prompt.onSelect(option.id),
                                  ),
                          ),
                      ],
                    ),
                  ),
                if (primaryOptions.isNotEmpty) const SizedBox(width: 8),
                _buildOverflowMenu(context, prompt, overflowOptions),
              ],
            ),
            for (final option in primaryOptions)
              if (option.securityWarning case final warning?
                  when warning.displayText.isNotEmpty) ...[
                const SizedBox(height: FluttyTheme.spacingXs),
                _buildSecurityWarningCallout(
                  context,
                  option: option,
                  warning: warning,
                  showOptionName: primaryOptions.length > 1,
                ),
              ],
          ],
        );
      },
    );
  }

  Widget _buildInteraction(
    BuildContext context,
    AcpToolPermissionPrompt prompt,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mono = AcpChatTypography.monoStyleOf(context);
    final iconColor = legibleColor(
      scheme.primary,
      background: scheme.surfaceContainerHigh,
      minimumContrast: 3,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Icon(Icons.help_outline, size: 20, color: iconColor),
            const SizedBox(width: FluttyTheme.spacingSm),
            Expanded(
              child: Text(
                prompt.title,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall,
              ),
            ),
          ],
        ),
        if (prompt.locationLine case final location?) ...[
          const SizedBox(height: 2),
          Text(
            location,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: mono.copyWith(
              color: scheme.onSurfaceVariant,
              fontSize: 11.5,
            ),
          ),
        ],
        if (prompt.description case final description?) ...[
          const SizedBox(height: FluttyTheme.spacingXs),
          Text(
            description,
            maxLines: 6,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
        const SizedBox(height: FluttyTheme.spacingSm),
        for (final (index, option) in prompt.options.indexed) ...[
          if (index > 0) const SizedBox(height: FluttyTheme.spacingXs),
          OutlinedButton(
            style: OutlinedButton.styleFrom(
              alignment: Alignment.centerLeft,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              minimumSize: const Size(44, 44),
            ),
            onPressed: busy
                ? null
                : () => onResolve(() => prompt.onSelect(option.id)),
            child: Text(option.name.isEmpty ? option.id : option.name),
          ),
          if (option.securityWarning case final warning?
              when warning.displayText.isNotEmpty) ...[
            const SizedBox(height: 4),
            _buildSecurityWarningCallout(
              context,
              option: option,
              warning: warning,
              showOptionName: false,
            ),
          ],
        ],
        const SizedBox(height: FluttyTheme.spacingXs),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            style: TextButton.styleFrom(
              foregroundColor: scheme.onSurfaceVariant,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              minimumSize: const Size(44, 36),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: busy ? null : () => onResolve(prompt.onCancel),
            child: const Text('Dismiss'),
          ),
        ),
      ],
    );
  }

  Widget _buildSecurityWarningCallout(
    BuildContext context, {
    required AcpPermissionOption option,
    required AcpPermissionSecurityWarning warning,
    required bool showOptionName,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final fill = Color.alphaBlend(
      scheme.tertiary.withValues(alpha: 0.12),
      scheme.surfaceContainerHigh,
    );
    final warningColor = legibleColor(scheme.tertiary, background: fill);
    final textColor = legibleColor(scheme.onSurface, background: fill);
    final optionLabel = option.name.isEmpty ? option.id : option.name;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
        border: Border.all(color: warningColor.withValues(alpha: 0.45)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(
                Icons.warning_amber_rounded,
                size: 16,
                color: warningColor,
              ),
            ),
            const SizedBox(width: FluttyTheme.spacingXs),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (showOptionName)
                    Text(
                      optionLabel,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: warningColor,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  Text(
                    warning.displayText,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: textColor,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildOverflowMenu(
    BuildContext context,
    AcpToolPermissionPrompt prompt,
    List<AcpPermissionOption> overflowOptions,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final menuItemStyle = TerminalMenuStyles.overflowItemButtonStyle(context);
    final menuSurface = TerminalMenuStyles.surfaceColor(context);
    final warningInk = legibleColor(scheme.tertiary, background: menuSurface);
    return MenuAnchor(
      controller: _moreMenu,
      onOpen: () => widget.onMenuOpened?.call(_moreMenu),
      childFocusNode: TerminalMenuStyles.anchorFocusNode,
      // Keep persistent scopes and warnings inside the safe area even with
      // large text. The menu scrolls vertically when its rows need to wrap.
      crossAxisUnconstrained: false,
      style: TerminalMenuStyles.overflowMenuStyle(context),
      menuChildren: [
        for (final option in overflowOptions)
          MenuItemButton(
            overflowAxis: Axis.vertical,
            style: menuItemStyle,
            leadingIcon: Icon(
              switch (option.kind) {
                AcpPermissionOptionKind.allowAlways => Icons.all_inclusive,
                AcpPermissionOptionKind.rejectAlways ||
                AcpPermissionOptionKind.rejectOnce => Icons.block,
                _ => Icons.check_circle_outline,
              },
              size: 18,
              color:
                  option.kind == AcpPermissionOptionKind.rejectAlways ||
                      option.kind == AcpPermissionOptionKind.rejectOnce
                  ? scheme.error
                  : scheme.onSurface,
            ),
            onPressed: busy
                ? null
                : () => onResolve(() => prompt.onSelect(option.id)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  option.name.isEmpty ? option.id : option.name,
                  style: TextStyle(
                    color:
                        option.kind == AcpPermissionOptionKind.rejectAlways ||
                            option.kind == AcpPermissionOptionKind.rejectOnce
                        ? legibleColor(scheme.error, background: menuSurface)
                        : scheme.onSurface,
                  ),
                ),
                if (option.kind == AcpPermissionOptionKind.allowAlways)
                  Text(
                    'Approve similar requests automatically',
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  )
                else if (option.kind == AcpPermissionOptionKind.rejectAlways)
                  Text(
                    'Deny similar requests automatically',
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                if (option.securityWarning case final warning?
                    when warning.displayText.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 260),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 1),
                          child: Icon(
                            Icons.warning_amber_rounded,
                            size: 14,
                            color: warningInk,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            warning.displayText,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: warningInk),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        if (overflowOptions.isNotEmpty) const Divider(height: 1),
        MenuItemButton(
          overflowAxis: Axis.vertical,
          style: menuItemStyle,
          leadingIcon: Icon(
            Icons.close_rounded,
            size: 18,
            color: scheme.onSurfaceVariant,
          ),
          onPressed: busy ? null : () => onResolve(prompt.onCancel),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Cancel request', style: TextStyle(color: scheme.onSurface)),
              Text(
                'Dismiss without answering',
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ],
      builder: (context, controller, child) => PopScope(
        // System Back dismisses persistent choices before leaving the chat.
        canPop: !controller.isOpen,
        onPopInvokedWithResult: widget.onMenuOpened != null
            ? null
            : (didPop, _) {
                if (!didPop && controller.isOpen) controller.close();
              },
        child: OutlinedButton.icon(
          style: OutlinedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
            minimumSize: const Size(48, 48),
          ),
          onPressed: busy
              ? null
              : () {
                  if (controller.isOpen) {
                    controller.close();
                  } else {
                    controller.open();
                  }
                },
          icon: const Icon(Icons.more_horiz, size: 18),
          label: const Text('More'),
        ),
      ),
    );
  }

  Widget _optionButton(
    BuildContext context, {
    required AcpPermissionOption option,
    required VoidCallback? onPressed,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final label = Text(option.name.isEmpty ? option.id : option.name);
    if (option.kind == AcpPermissionOptionKind.allowOnce) {
      return FilledButton(
        style: FilledButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
          minimumSize: const Size(48, 48),
        ),
        onPressed: onPressed,
        child: label,
      );
    }
    if (option.kind == AcpPermissionOptionKind.rejectOnce ||
        option.kind == AcpPermissionOptionKind.rejectAlways) {
      return OutlinedButton(
        style: OutlinedButton.styleFrom(
          foregroundColor: scheme.onSurface,
          side: BorderSide(
            color: scheme.onSurfaceVariant.withValues(alpha: 0.60),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
          minimumSize: const Size(48, 48),
        ),
        onPressed: onPressed,
        child: label,
      );
    }
    if (option.kind == AcpPermissionOptionKind.allowAlways) {
      return OutlinedButton.icon(
        style: OutlinedButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          minimumSize: const Size(44, 44),
        ),
        onPressed: onPressed,
        icon: const Icon(Icons.all_inclusive, size: 16),
        label: label,
      );
    }
    return OutlinedButton(
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        minimumSize: const Size(44, 44),
      ),
      onPressed: onPressed,
      child: label,
    );
  }

  Widget _buildWrite(BuildContext context, AcpWritePermissionPrompt prompt) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final iconColor = legibleColor(
      scheme.primary,
      background: resolveAcpFloatingSurfaceColor(scheme),
      minimumContrast: 3,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Icon(Icons.edit_outlined, size: 20, color: iconColor),
            const SizedBox(width: FluttyTheme.spacingSm),
            Expanded(
              child: Text(
                prompt.title,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall,
              ),
            ),
          ],
        ),
        // A neighboring write may have exactly the same basename. Keep
        // both destinations visible and add scope to the selected one.
        for (final detail in [
          if (widget.reviewing) ?prompt.locationLine,
          ?prompt.fullPath,
        ])
          Padding(
            padding: const EdgeInsets.only(top: FluttyTheme.spacingXs),
            child: Text(
              detail,
              style: AcpChatTypography.monoStyleOf(context).copyWith(
                color: detail == prompt.fullPath
                    ? scheme.onSurface
                    : scheme.onSurfaceVariant,
                fontSize: 13,
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.only(top: FluttyTheme.spacingXs),
          child: Text(
            '${prompt.contentBytes} bytes',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        if (prompt.revealContent != null)
          _WriteContentReview(reveal: prompt.revealContent!),
        const SizedBox(height: FluttyTheme.spacingSm),
        AdaptiveButtonRow(
          children: [
            FilledButton(
              onPressed: busy ? null : () => onResolve(prompt.onApprove),
              child: const Text('Approve write'),
            ),
            if (widget.reviewing)
              OutlinedButton(
                onPressed: busy ? null : () => onResolve(prompt.onReject),
                child: const Text('Reject write'),
              )
            else
              TextButton.icon(
                style: TextButton.styleFrom(
                  foregroundColor: legibleColor(
                    scheme.error,
                    background: resolveAcpFloatingSurfaceColor(scheme),
                  ),
                ),
                onPressed: busy ? null : () => onResolve(prompt.onReject),
                icon: const Icon(Icons.close, size: 16),
                label: const Text('Reject write'),
              ),
          ],
        ),
      ],
    );
  }
}

/// An explicit, on-demand reveal of a pending write's body.
class _WriteContentReview extends StatefulWidget {
  const _WriteContentReview({required this.reveal});

  final String Function() reveal;

  @override
  State<_WriteContentReview> createState() => _WriteContentReviewState();
}

class _WriteContentReviewState extends State<_WriteContentReview> {
  bool _shown = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (!_shown) {
      return Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          onPressed: () => setState(() => _shown = true),
          icon: const Icon(Icons.visibility_outlined, size: 18),
          label: const Text('Review changes'),
        ),
      );
    }
    return Container(
      margin: const EdgeInsets.only(top: FluttyTheme.spacingXs),
      constraints: const BoxConstraints(maxHeight: 180),
      width: double.infinity,
      padding: const EdgeInsets.all(FluttyTheme.spacingSm),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
      ),
      child: SingleChildScrollView(
        child: SelectableText(
          widget.reveal(),
          style: theme.textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
        ),
      ),
    );
  }
}
