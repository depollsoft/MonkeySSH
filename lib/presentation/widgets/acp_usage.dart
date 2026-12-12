import 'dart:math' as math;

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart';
import '../models/acp_timeline.dart';
import 'acp_chat_typography.dart';
import 'acp_tool_chrome.dart' show acpLineHeight;

/// Renders token-usage and context-window metrics as unobtrusive, monospace
/// session metadata.
///
/// Renders nothing when [usage] carries no data.
class AcpUsageView extends StatelessWidget {
  /// Creates a usage view.
  const AcpUsageView({required this.usage, this.trailing, super.key});

  /// The usage metrics to render.
  final AcpUsage usage;

  /// Live indicator kept beside the final detail when the metrics wrap.
  final Widget? trailing;

  String _formatTokens(int tokens) {
    if (tokens < 1000) {
      return '$tokens';
    }
    final thousands = tokens / 1000;
    final text = thousands >= 100 || thousands == thousands.roundToDouble()
        ? thousands.toStringAsFixed(0)
        : thousands.toStringAsFixed(1);
    return '${text}k';
  }

  String? _formatCost(BuildContext context) {
    final amount = usage.costAmount;
    final currency = usage.currency;
    if (amount == null || currency == null) return null;
    final locale = Localizations.localeOf(context).toString();
    if (!RegExp(r'^[A-Z]{3}$').hasMatch(currency)) {
      final decimal = NumberFormat.decimalPattern(locale)
        ..maximumFractionDigits = 6;
      return amount > 0 && amount < 0.000001
          ? '<${decimal.format(0.000001)} $currency'
          : '${decimal.format(amount)} $currency';
    }
    final formatter = NumberFormat.currency(
      locale: locale,
      name: currency,
      symbol: '$currency ',
    );
    final unit = math.pow(10, -formatter.maximumFractionDigits);
    if (amount > 0 && amount < unit) return '<${formatter.format(unit)}';
    return formatter.format(amount);
  }

  String? _formatTurnSummary() {
    final parts = <String>[];
    final input = usage.inputTokens;
    final output = usage.outputTokens;
    final total = usage.turnTotalTokens;
    final cachedRead = usage.cachedReadTokens;
    final cachedWrite = usage.cachedWriteTokens;
    final thought = usage.thoughtTokens;

    if (input != null) {
      parts.add('${_formatTokens(input)} in');
    }
    if (output != null) {
      parts.add('${_formatTokens(output)} out');
    }
    if (parts.isEmpty && total != null) {
      parts.add('${_formatTokens(total)} tokens');
    }
    if (cachedRead != null && cachedRead > 0) {
      parts.add('${_formatTokens(cachedRead)} cached');
    }
    if (cachedWrite != null && cachedWrite > 0) {
      parts.add('${_formatTokens(cachedWrite)} cache write');
    }
    if (thought != null && thought > 0) {
      parts.add('${_formatTokens(thought)} thought');
    }
    if (parts.isEmpty) {
      return null;
    }
    return 'Last turn: ${parts.join(' · ')}';
  }

  Widget _buildModelBadge(
    ThemeData theme,
    ColorScheme scheme,
    TextStyle labelStyle,
    String model,
  ) {
    final fill = theme.brightness == Brightness.dark
        ? scheme.surfaceContainerHighest
        : scheme.surfaceContainerHigh;
    final foreground = legibleColor(scheme.onSurfaceVariant, background: fill);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: scheme.outlineVariant.withValues(
            alpha: theme.brightness == Brightness.dark ? 0.5 : 0.75,
          ),
          width: 0.5,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        child: Text(
          model,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: labelStyle.copyWith(
            color: foreground,
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!usage.hasData) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final labelStyle = AcpChatTypography.monoStyleOf(context)
        .copyWith(fontSize: 11, color: scheme.onSurfaceVariant);

    final used = usage.contextUsedTokens;
    final window = usage.contextWindow;
    final stats = used == null
        ? ''
        : window != null && window > 0
        ? '${_formatTokens(used)} / ${_formatTokens(window)} context'
        : '${_formatTokens(used)} context tokens';
    final cost = _formatCost(context);
    final fraction = usage.contextFraction;
    final turnSummary = _formatTurnSummary();
    final rawModel = usage.modelLabel?.trim();
    final model = rawModel != null && rawModel.isNotEmpty ? rawModel : null;
    final hasPrimaryRow = usage.hasContextData || cost != null || model != null;

    if (!hasPrimaryRow && turnSummary == null) {
      return const SizedBox.shrink();
    }

    Widget withTrailing(Widget detail) {
      final indicator = trailing;
      if (indicator == null) return detail;
      return Row(
        mainAxisSize: MainAxisSize.min,
        spacing: FluttyTheme.spacingXs,
        children: [
          Flexible(child: detail),
          indicator,
        ],
      );
    }

    final semanticParts = <String>[
      'Usage',
      if (model != null) 'model $model',
      if (cost != null) 'session cost $cost',
      if (fraction != null) 'context ${(fraction * 100).round()} percent',
      ?turnSummary,
    ];

    final contextDetails = <Widget>[
      if (stats.isNotEmpty) Text(stats, style: labelStyle),
      if (fraction != null) ...[
        SizedBox(
          width: 48,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: fraction,
              minHeight: 4,
              backgroundColor: scheme.outlineVariant,
              valueColor: AlwaysStoppedAnimation<Color>(scheme.primary),
            ),
          ),
        ),
        Text('${(fraction * 100).round()}%', style: labelStyle),
      ],
    ];
    final extras = <Widget>[
      if (cost != null) Text(cost, style: labelStyle),
      if (model != null) _buildModelBadge(theme, scheme, labelStyle, model),
    ];
    final lastGroup = extras.isEmpty ? contextDetails : extras;
    if (lastGroup.isNotEmpty) {
      lastGroup.last = withTrailing(lastGroup.last);
    }
    final rows = <Widget>[
      if (lastGroup.isNotEmpty)
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: FluttyTheme.spacingSm,
          runSpacing: FluttyTheme.spacingXs,
          children: [
            if (contextDetails.isNotEmpty)
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: FluttyTheme.spacingXs,
                children: contextDetails,
              ),
            ...extras,
          ],
        ),
    ];
    if (turnSummary != null) {
      final turn = Text(turnSummary, style: labelStyle);
      rows.add(rows.isEmpty ? withTrailing(turn) : turn);
    }

    // Keep the icon in its own column. Wrapped metrics and the last turn
    // both start under the first number, even on a narrow screen.
    const iconSize = 13.0;
    final icon = SizedBox(
      height: math.max(iconSize, acpLineHeight(context, labelStyle)),
      child: Center(
        child: Icon(
          Icons.data_usage_rounded,
          size: iconSize,
          color: scheme.onSurfaceVariant,
        ),
      ),
    );
    return Semantics(
      container: true,
      label: semanticParts.join(', '),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: FluttyTheme.spacingXs,
        children: [
          icon,
          if (rows.isNotEmpty)
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                spacing: FluttyTheme.spacingXs,
                children: rows,
              ),
            )
          else
            ?trailing,
        ],
      ),
    );
  }
}
