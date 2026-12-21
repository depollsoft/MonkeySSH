import 'package:collection/collection.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/a2ui.dart';
import '../../domain/models/acp_json.dart';
import '../../domain/models/mcp_ui.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import 'acp_chat_typography.dart';
import 'acp_mcp_app_actions.dart';
import 'acp_tool_chrome.dart';

/// Native, per-tool A2UI view. Loading a remote template requires a tap.
/// The remote layout has no access to navigation, the WebView or the network.
class AcpA2uiCard extends StatefulWidget {
  /// Creates a card for one attachment and its originating server.
  const AcpA2uiCard({
    required this.attachment,
    required this.actions,
    required this.provenance,
    required this.toolTitle,
    super.key,
  });

  /// Timeline entry that owns the surface.
  final McpUiAttachment attachment;

  /// Session-scoped permissions and MCP transport.
  final AcpMcpAppActionsData? actions;

  /// Human-readable server name outside the provider's layout.
  final String provenance;

  /// A tool row already provides the outer frame and title.
  final String? toolTitle;

  @override
  State<AcpA2uiCard> createState() => _AcpA2uiCardState();
}

class _AcpA2uiCardState extends State<AcpA2uiCard> {
  A2uiDocument? _document;
  var _busy = false;
  var _confirming = false;
  var _expanded = true;
  var _generation = 0;
  String? _error;
  String? _response;
  final _invalidEdits = <(String, String)>{};

  bool get _linked =>
      isA2uiUri(widget.attachment.resourceUri) &&
      widget.attachment.resourceUri != widget.attachment.inlineResource?.uri;

  @override
  void initState() {
    super.initState();
    _reset();
  }

  @override
  void didUpdateWidget(AcpA2uiCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.attachment.inlineResource !=
            widget.attachment.inlineResource ||
        oldWidget.attachment.isCancelled != widget.attachment.isCancelled ||
        !const DeepCollectionEquality().equals(
          oldWidget.attachment.toolResult,
          widget.attachment.toolResult,
        )) {
      _reset();
    }
  }

  void _reset() {
    _generation++;
    _busy = false;
    _confirming = false;
    _error = null;
    _response = null;
    _document = null;
    _invalidEdits.clear();
    if (_linked || widget.attachment.isCancelled) return;
    try {
      _document = _parse();
      if (_document!.surfaces.isEmpty) throw const FormatException();
    } on FormatException {
      _error = 'This view has an unsupported layout or invalid data.';
    }
  }

  A2uiDocument _parse([List<String> templates = const []]) =>
      A2uiDocument().apply(
        templates: templates,
        result: widget.attachment.toolResult,
        inline: widget.attachment.inlineResource?.a2uiJson,
      );

  Future<void> _load() async {
    final read = widget.actions?.readResource;
    final server = widget.attachment.serverId;
    if (_busy || read == null || server == null) return;
    final generation = _generation;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final uri = widget.attachment.resourceUri;
      final template = await read(serverId: server, uri: uri);
      if (!mounted || generation != _generation) return;
      if (template.uri != uri || template.a2uiJson == null) {
        throw const FormatException();
      }
      final document = _parse([template.a2uiJson!]);
      if (document.surfaces.isEmpty) throw const FormatException();
      _document = document;
    } on Object {
      if (mounted && generation == _generation) {
        _error = 'Could not load this A2UI layout.';
      }
    } finally {
      if (mounted && generation == _generation) setState(() => _busy = false);
    }
  }

  Future<void> _submit(A2uiSurface surface, String id) async {
    final attachment = widget.attachment;
    final server = attachment.serverId;
    if (_busy ||
        _confirming ||
        server == null ||
        widget.actions?.callTool == null) {
      return;
    }
    final generation = _generation;
    // Approval is local. Keep the form steady while the dialog is open.
    _confirming = true;
    var receivedReply = false;
    try {
      final args = surface.action(id);
      final confirmed = await confirmMcpUiCallTool(
        context,
        attachment: attachment,
        toolName: 'a2ui_action',
        actionName: args['name']! as String,
        arguments: args,
      );
      if (!mounted || !confirmed || generation != _generation) return;
      final call = widget.actions?.callTool;
      if (call == null) return;
      setState(() {
        _busy = true;
        _error = null;
        _response = null;
      });
      final result = await call(
        serverId: server,
        name: 'a2ui_action',
        arguments: args,
      );
      if (!mounted || generation != _generation) return;
      receivedReply = result['isError'] != true;
      _document = _document!.apply(result: result);
      final content = result['content'];
      if (content is List) {
        for (final item in content) {
          if (item case {'type': 'text', 'text': final String text}) {
            if (item['annotations'] case {'audience': final List audience}
                when audience.isNotEmpty && !audience.contains('user')) {
              continue;
            }
            _response = text;
            break;
          }
        }
      }
      _response ??= 'Action completed.';
    } on Object {
      if (mounted && generation == _generation) {
        _error = receivedReply
            ? 'The server replied, but this view could not display the result.'
            : _busy
            ? 'Could not confirm the result. Check the server before trying again.'
            : 'Could not prepare this action. Check the form values.';
      }
    } finally {
      if (mounted && generation == _generation) {
        _confirming = false;
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final attachment = widget.attachment;
    final document = _document;
    final canLoad =
        _linked &&
        attachment.canFetchRemoteResource &&
        widget.actions?.readResource != null;
    final canSubmit =
        attachment.canCallTools && widget.actions?.callTool != null;
    final surfaces = AcpToolSurfaces.of(context);
    final readOnly =
        !canSubmit && document != null && document.surfaces.isNotEmpty;
    final source = attachment.serverName ?? widget.provenance;
    final title = widget.toolTitle != null
        ? 'A2UI · ${source == widget.toolTitle ? attachment.title : source}'
        : attachment.title;
    final body = Material(
      type: MaterialType.transparency,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.toolTitle != null)
            Divider(height: 1, color: surfaces.divider),
          Semantics(
            button: true,
            expanded: _expanded,
            child: InkWell(
              onTap: () => setState(() => _expanded = !_expanded),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    vertical: AcpCardMetrics.rowVerticalPadding,
                    horizontal: widget.toolTitle != null
                        ? FluttyTheme.spacingXs
                        : AcpCardMetrics.inset,
                  ),
                  child: Row(
                    children: [
                      AcpCardLeading(
                        child: Icon(
                          Icons.layers_outlined,
                          color: surfaces.mutedText,
                          size: AcpCardMetrics.leadingExtent,
                        ),
                      ),
                      const SizedBox(width: AcpCardMetrics.leadingGap),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: AcpChatTypography.monoStyleOf(context)
                                  .copyWith(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: scheme.onSurface,
                                  ),
                            ),
                            if (widget.toolTitle == null)
                              Text(
                                'A2UI · $source',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: surfaces.mutedText,
                                ),
                              ),
                            if (readOnly)
                              Text(
                                'Read only',
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: surfaces.mutedText,
                                ),
                              ),
                          ],
                        ),
                      ),
                      Icon(
                        _expanded ? Icons.expand_less : Icons.expand_more,
                        size: AcpCardMetrics.disclosureSize,
                        color: surfaces.mutedText,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (_expanded) ...[
            if (_busy)
              LinearProgressIndicator(
                semanticsLabel: document == null
                    ? 'Loading view'
                    : 'Sending action',
              ),
            Padding(
              padding: widget.toolTitle != null
                  ? const EdgeInsets.fromLTRB(
                      FluttyTheme.spacingSm,
                      FluttyTheme.spacingXs,
                      FluttyTheme.spacingSm,
                      FluttyTheme.spacingSm,
                    )
                  : const EdgeInsets.fromLTRB(
                      FluttyTheme.spacingMd,
                      FluttyTheme.spacingXs,
                      FluttyTheme.spacingMd,
                      FluttyTheme.spacingMd,
                    ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 12,
                children: [
                  if (attachment.isCancelled)
                    const Text('This tool did not finish.')
                  else if (document != null) ...[
                    for (final surface in document.surfaces)
                      KeyedSubtree(
                        key: ObjectKey(surface),
                        child: _node(
                          context,
                          surface,
                          'root',
                          canSubmit && !_busy,
                        ),
                      ),
                  ] else if (_linked && !canLoad)
                    const Text(
                      'Connect to the original server to load this view.',
                    ),
                  if (_error case final String message)
                    _status(context, message, error: true)
                  else if (_response case final String message)
                    _status(context, message),
                  if (canLoad && document == null && !attachment.isCancelled)
                    OutlinedButton.icon(
                      onPressed: _busy ? null : _load,
                      icon: const Icon(Icons.download_outlined),
                      label: Text(_error == null ? 'Load view' : 'Try again'),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
    return widget.toolTitle != null
        ? body
        : AcpCardFrame(
            color: surfaces.header,
            borderColor: surfaces.border,
            child: body,
          );
  }

  Widget _status(BuildContext context, String message, {bool error = false}) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final color = legibleColor(
      error ? scheme.error : scheme.onSurfaceVariant,
      background: AcpToolSurfaces.of(context).header,
    );
    return Semantics(
      liveRegion: true,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            error ? Icons.error_outline : Icons.check_circle_outline,
            size: 18,
            color: color,
          ),
          const SizedBox(width: FluttyTheme.spacingSm),
          Expanded(
            child: Text(
              message,
              style: theme.textTheme.bodyMedium?.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
  }

  Widget _node(
    BuildContext context,
    A2uiSurface surface,
    String id,
    bool interactive, {
    bool inButton = false,
  }) {
    final node = surface.component(id);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final enabled = interactive && surface.resolve(node['enabled']) != false;
    final value = surface.resolve(node['value']);
    final path = surface.binding(node['value']);
    String text(Object? raw) => switch (surface.resolve(raw)) {
      final String s => s,
      final num n => n.toString(),
      final bool b => b.toString(),
      _ => '',
    };
    final label = text(node['label']);
    void change(Object? data) {
      if (path == null) return;
      setState(() {
        try {
          surface.write(path, data);
          _invalidEdits.remove((surface.id, id));
          _response = null;
          if (_invalidEdits.isEmpty) _error = null;
        } on FormatException {
          _invalidEdits.add((surface.id, id));
          _error = 'This value is too large for the form.';
        }
      });
    }

    Widget child(Object? key) =>
        _node(context, surface, key! as String, enabled, inButton: inButton);
    switch (node['component']) {
      case 'Card':
        return DecoratedBox(
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
          ),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: child(node['child']),
          ),
        );
      case 'Column' || 'Row' || 'List':
        final children = (node['children']! as List).cast<String>();
        final horizontal =
            node['component'] == 'Row' ||
            (node['component'] == 'List' && node['direction'] == 'horizontal');
        if (horizontal && children.length <= 4) {
          return LayoutBuilder(
            builder: (context, bounds) {
              final minWidth = MediaQuery.textScalerOf(context).scale(110);
              if (bounds.maxWidth < children.length * minWidth) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 10,
                  children: children.map(child).toList(),
                );
              }
              return Row(
                spacing: 10,
                children: [
                  for (final c in children)
                    if (surface.component(c)['component'] == 'Icon')
                      child(c)
                    else
                      Expanded(child: child(c)),
                ],
              );
            },
          );
        }
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: children.map(child).toList(),
        );
      case 'Divider':
        return const Divider(height: 1);
      case 'Text':
        final raw = text(node['text']);
        if (inButton) return Text(raw, textAlign: TextAlign.center);
        final style = switch (node['variant']) {
          'h1' || 'h2' => theme.textTheme.titleLarge,
          'h3' || 'h4' || 'h5' || 'h6' => theme.textTheme.titleMedium,
          'caption' => theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
          _ =>
            raw.startsWith('# ')
                ? theme.textTheme.titleLarge
                : theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurface),
        };
        return Text(
          raw.startsWith('# ') ? raw.substring(2) : raw,
          style: style,
        );
      case 'Icon':
        return Icon(switch (text(node['name'])) {
          'check' ||
          'check_circle' ||
          'checkCircle' => Icons.check_circle_outline,
          'star' => Icons.star_outline,
          'mail' || 'email' => Icons.mail_outline,
          'calendar' || 'calendar_today' => Icons.calendar_today_outlined,
          'schedule' || 'clock' => Icons.schedule,
          'person' => Icons.person_outline,
          'warning' => Icons.warning_amber_rounded,
          'location_on' || 'locationOn' => Icons.location_on_outlined,
          _ => Icons.info_outline,
        }, color: inButton ? null : scheme.onSurfaceVariant);
      case 'Button':
        final onPressed = enabled && _invalidEdits.isEmpty
            ? () => _submit(surface, id)
            : null;
        final content = _node(
          context,
          surface,
          node['child']! as String,
          false,
          inButton: true,
        );
        final accessibleName = surface.buttonLabel(id);
        final buttonContent = accessibleName == null
            ? content
            : Semantics(
                label: accessibleName,
                excludeSemantics: true,
                child: content,
              );
        return node['variant'] == 'borderless' || node['variant'] == 'secondary'
            ? OutlinedButton(onPressed: onPressed, child: buttonContent)
            : FilledButton(onPressed: onPressed, child: buttonContent);
      case 'TextField':
        return _BoundTextField(
          key: ValueKey(id),
          value: value is String ? value : '',
          label: label,
          variant: AcpJson.string(node, 'variant'),
          onChanged: enabled && path != null ? change : null,
        );
      case 'CheckBox':
        return CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          visualDensity: VisualDensity.standard,
          controlAffinity: ListTileControlAffinity.leading,
          value: value == true,
          title: Text(
            label,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: scheme.onSurface,
            ),
          ),
          onChanged: enabled && path != null ? change : null,
        );
      case 'ChoicePicker':
        final selection = value is List
            ? value.whereType<String>().toList()
            : <String>[];
        final multi = node['variant'] == 'multipleSelection';
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 6,
          children: [
            if (label.isNotEmpty)
              Text(label, style: theme.textTheme.labelLarge),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final opt
                    in (node['options']! as List)
                        .whereType<Map<Object?, Object?>>())
                  ChoiceChip(
                    materialTapTargetSize: MaterialTapTargetSize.padded,
                    label: Text(text(opt['label'])),
                    labelStyle: !enabled || path == null
                        ? theme.textTheme.labelLarge?.copyWith(
                            color: scheme.onSurface,
                          )
                        : null,
                    disabledColor: scheme.surfaceContainerHigh,
                    checkmarkColor: !enabled || path == null
                        ? scheme.onSurface
                        : null,
                    selected: selection.contains(opt['value']),
                    onSelected: enabled && path != null
                        ? (selected) {
                            final option = opt['value']! as String;
                            if (!multi) {
                              change([option]);
                              return;
                            }
                            if (selected) {
                              selection.add(option);
                            } else {
                              selection.remove(option);
                            }
                            change(selection);
                          }
                        : null,
                  ),
              ],
            ),
          ],
        );
      case 'Slider':
        final min = AcpJson.number(node, 'min')?.toDouble() ?? 0;
        final max = AcpJson.number(node, 'max')?.toDouble() ?? 100;
        if (!min.isFinite ||
            !max.isFinite ||
            !(max - min).isFinite ||
            max <= min) {
          return const Text('Invalid range');
        }
        final current = value is num ? value.toDouble().clamp(min, max) : min;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('$label  ${current.toStringAsFixed(1)}'),
            Slider(
              min: min,
              max: max,
              value: current,
              divisions: AcpJson.integer(node, 'steps'),
              semanticFormatterCallback: (v) =>
                  '$label ${v.toStringAsFixed(1)}',
              onChanged: enabled && path != null ? change : null,
            ),
          ],
        );
      default:
        return const SizedBox.shrink();
    }
  }
}

// Each control owns its selection and focus even when several fields read
// the same model path. User edits already have the right text and must not
// have their composing range reset when the surface rebuilds.
class _BoundTextField extends StatefulWidget {
  const _BoundTextField({
    required this.value,
    required this.label,
    required this.variant,
    required this.onChanged,
    super.key,
  });
  final String value;
  final String label;
  final String? variant;
  final ValueChanged<String>? onChanged;

  @override
  State<_BoundTextField> createState() => _BoundTextFieldState();
}

class _BoundTextFieldState extends State<_BoundTextField> {
  late final _controller = TextEditingController(text: widget.value);

  @override
  void didUpdateWidget(_BoundTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    final text = widget.value;
    if (oldWidget.value == text || _controller.text == text) return;
    final selection = _controller.selection;
    _controller.value = TextEditingValue(
      text: text,
      selection: selection.isValid
          ? selection.copyWith(
              baseOffset: selection.baseOffset.clamp(0, text.length),
              extentOffset: selection.extentOffset.clamp(0, text.length),
            )
          : selection,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => TextField(
    controller: _controller,
    readOnly: widget.onChanged == null,
    keyboardType: switch (widget.variant) {
      'email' => TextInputType.emailAddress,
      'tel' => TextInputType.phone,
      'number' => TextInputType.number,
      _ => null,
    },
    maxLines: widget.variant == 'longText' ? 3 : 1,
    maxLength: 4096,
    decoration: InputDecoration(labelText: widget.label, counterText: ''),
    onChanged: widget.onChanged,
  );
}
