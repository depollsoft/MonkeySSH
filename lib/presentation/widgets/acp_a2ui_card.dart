import 'package:collection/collection.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/a2ui.dart';
import '../../domain/models/acp_json.dart';
import '../../domain/models/mcp_ui.dart';
import 'acp_mcp_app_actions.dart';

/// Native, per-tool A2UI view. Loading a remote template requires a tap.
/// The remote layout has no access to navigation, the WebView or the network.
class AcpA2uiCard extends StatefulWidget {
  /// Creates a card for one attachment and its originating server.
  const AcpA2uiCard({
    required this.attachment,
    required this.actions,
    required this.provenance,
    super.key,
  });

  /// Timeline entry that owns the surface.
  final McpUiAttachment attachment;

  /// Session-scoped permissions and MCP transport.
  final AcpMcpAppActionsData? actions;

  /// Human-readable server name outside the provider's layout.
  final String provenance;

  @override
  State<AcpA2uiCard> createState() => _AcpA2uiCardState();
}

class _AcpA2uiCardState extends State<AcpA2uiCard> {
  A2uiDocument? _document;
  var _busy = false;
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
    _error = null;
    _response = null;
    _document = null;
    _invalidEdits.clear();
    if (_linked || widget.attachment.isCancelled) return;
    try {
      _document = _parse();
      if (_document!.surfaces.isEmpty) throw const FormatException();
    } on FormatException {
      _error = 'This view uses an unsupported layout or contains invalid data.';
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
    if (_busy || server == null || widget.actions?.callTool == null) return;
    final generation = _generation;
    setState(() {
      _busy = true;
      _error = null;
      _response = null;
    });
    try {
      final args = surface.action(id);
      final confirmed = await confirmMcpUiCallTool(
        context,
        attachment: attachment,
        toolName: 'a2ui_action',
        arguments: args,
      );
      if (!mounted || !confirmed || generation != _generation) return;
      final call = widget.actions?.callTool;
      if (call == null) return;
      final result = await call(
        serverId: server,
        name: 'a2ui_action',
        arguments: args,
      );
      if (!mounted || generation != _generation) return;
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
        _error = 'Could not complete this action. Your changes are still here.';
      }
    } finally {
      if (mounted && generation == _generation) setState(() => _busy = false);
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
    return Material(
      color: scheme.surface,
      shape: RoundedRectangleBorder(
        side: BorderSide(color: scheme.outlineVariant),
        borderRadius: BorderRadius.circular(FluttyTheme.radiusMd),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 14),
              child: Row(
                children: [
                  Icon(Icons.layers_outlined, color: scheme.primary, size: 22),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          attachment.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall,
                        ),
                        Text(
                          'A2UI · ${widget.provenance}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Icon(
                    _expanded ? Icons.expand_less : Icons.expand_more,
                    size: 20,
                  ),
                ],
              ),
            ),
          ),
          if (_expanded) ...[
            const Divider(height: 1),
            if (_busy) const LinearProgressIndicator(),
            Padding(
              padding: const EdgeInsets.all(16),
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
                    if (!canSubmit && document.surfaces.isNotEmpty)
                      Text(
                        'Read only',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ] else if (_linked && !canLoad)
                    const Text(
                      'Connect to the original server to load this view.',
                    ),
                  if (_error case final String message)
                    Text(
                      message,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: scheme.error,
                      ),
                    ),
                  if (_response case final String message)
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        message,
                        maxLines: 6,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium,
                      ),
                    ),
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
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: const EdgeInsets.all(14),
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
              if (bounds.maxWidth < children.length * 110) {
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
                : theme.textTheme.bodyMedium,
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
        }, color: inButton ? null : scheme.primary);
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
        return node['variant'] == 'borderless' || node['variant'] == 'secondary'
            ? OutlinedButton(onPressed: onPressed, child: content)
            : FilledButton(onPressed: onPressed, child: content);
      case 'TextField':
        return TextFormField(
          key: ValueKey(id),
          enabled: enabled && path != null,
          initialValue: value is String ? value : '',
          maxLines: node['variant'] == 'longText' ? 3 : 1,
          maxLength: 4096,
          decoration: InputDecoration(labelText: label, counterText: ''),
          onChanged: change,
        );
      case 'CheckBox':
        return CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          controlAffinity: ListTileControlAffinity.leading,
          value: value == true,
          title: Text(label),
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
                    label: Text(text(opt['label'])),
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
              onChanged: enabled && path != null ? change : null,
            ),
          ],
        );
      default:
        return const SizedBox.shrink();
    }
  }
}
