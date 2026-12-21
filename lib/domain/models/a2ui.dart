import 'dart:convert';

import 'acp_json.dart';
import 'mcp_ui.dart';

/// Bound both wire data and the size of a surface retained after updates.
const _maxBytes = 256 * 1024;
const _maxComponents = 128;
const _maxDepth = 24;

/// A2UI Basic catalog used by fixed templates.
const a2uiBasicCatalog =
    'https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json';

Never _invalid() => throw const FormatException('Unsupported A2UI view');

String _id(Object? value) =>
    value is String && value.isNotEmpty && value.length <= 256
    ? value
    : _invalid();

void _checkSize(Object? data) {
  // Metadata and structured results arrive decoded. A large exponent can
  // produce infinity even when the source was syntactically valid JSON.
  final String text;
  try {
    text = jsonEncode(data);
  } on Object catch (error) {
    if (error is! JsonUnsupportedObjectError) rethrow;
    _invalid();
  }
  if (text.length > _maxBytes || utf8.encode(text).length > _maxBytes) {
    _invalid();
  }
}

List<String> _segments(String path) {
  if (path == '/' || path.isEmpty) return const [];
  if (!path.startsWith('/') || path.length > 1024) _invalid();
  final parts = path.substring(1).split('/');
  if (parts.length > _maxDepth) _invalid();
  return parts
      .map((part) => part.replaceAll('~1', '/').replaceAll('~0', '~'))
      .toList();
}

Object? _replace(Object? old, List<String> path, int i, Object? value) {
  if (i == path.length) return value;
  final key = path[i];
  if (old is List) {
    final index = int.tryParse(key);
    if (index == null || index < 0 || index >= old.length) _invalid();
    final list = List<Object?>.of(old);
    if (i + 1 == path.length && value == null) {
      list.removeAt(index);
    } else {
      list[index] = _replace(list[index], path, i + 1, value);
    }
    return list;
  }
  final map = AcpJson.object(old) ?? <String, Object?>{};
  if (i + 1 == path.length && value == null) {
    map.remove(key);
  } else {
    map[key] = _replace(map[key], path, i + 1, value);
  }
  return map;
}

/// One card's private surface state. Server updates are applied to a copy,
/// so failed replies cannot leave an edited form half updated.
final class A2uiDocument {
  /// Starts an isolated document for this tool result.
  A2uiDocument();

  final _surfaces = <String, A2uiSurface>{};

  /// Active surfaces in creation order.
  Iterable<A2uiSurface> get surfaces => _surfaces.values;

  /// Applies linked templates, UI-only messages, then visible inline updates.
  A2uiDocument apply({
    Iterable<String> templates = const [],
    AcpJsonMap? result,
    String? inline,
  }) {
    if (result?['isError'] == true ||
        (result?['resultType'] ?? 'complete') != 'complete') {
      _invalid();
    }
    final next = A2uiDocument();
    for (final old in surfaces) {
      next._surfaces[old.id] = A2uiSurface._(old.id, old._model)
        .._components.addAll(old._components);
    }
    var count = 0;
    var bytes = 0;
    final explicit = <String>{};
    void messages(Object? raw) {
      if (raw is! List || (count += raw.length) > 128) _invalid();
      for (final item in raw) {
        final frame = AcpJson.object(item) ?? _invalid();
        if (frame['version'] != '1.0' &&
            frame['version'] != 'v0.9' &&
            frame['version'] != '0.9') {
          _invalid();
        }
        final operation = frame.keys.where(
          const {
            'createSurface',
            'updateComponents',
            'updateDataModel',
            'deleteSurface',
          }.contains,
        );
        if (operation.length != 1) _invalid();
        final body = AcpJson.objectField(frame, operation.single) ?? _invalid();
        final id = _id(body['surfaceId']);
        switch (operation.single) {
          case 'deleteSurface':
            next._surfaces.remove(id);
          case 'createSurface':
            final catalog = body['catalogId'];
            if ((catalog != a2uiBasicCatalog &&
                    catalog !=
                        'https://a2ui.org/specification/v0_9/catalogs/basic/catalog.json' &&
                    catalog !=
                        'https://a2ui.org/specification/v0_9/standard_catalog_definition.json') ||
                body['sendDataModel'] == true ||
                next._surfaces.length >= 4 ||
                next._surfaces.containsKey(id)) {
              _invalid();
            }
            final surface = A2uiSurface._(
              id,
              body['dataModel'] ?? <String, Object?>{},
            );
            if (body.containsKey('dataModel')) explicit.add(id);
            next._surfaces[id] = surface;
            if (body.containsKey('components')) {
              surface._update(body['components']);
            }
          case 'updateComponents':
            (next._surfaces[id] ?? _invalid())._update(body['components']);
          case 'updateDataModel':
            final surface = next._surfaces[id] ?? _invalid();
            if (!body.containsKey('value') ||
                (body.containsKey('path') && body['path'] is! String)) {
              _invalid();
            }
            explicit.add(id);
            surface.write(AcpJson.string(body, 'path') ?? '/', body['value']);
        }
      }
    }

    void parse(String raw) {
      if (raw.length > _maxBytes ||
          (bytes += utf8.encode(raw).length) > _maxBytes) {
        _invalid();
      }
      final decoded = jsonDecode(
        raw,
        reviver: (_, value) {
          if (value is num && !value.isFinite) _invalid();
          return value;
        },
      );
      messages(AcpJson.list(decoded));
    }

    for (final template in templates) {
      parse(template);
    }
    // Only updates in this call outrank its structured data. A template's
    // own values are placeholders, including those set via updateDataModel.
    final implicitTarget = templates.isNotEmpty && next._surfaces.length == 1
        ? next._surfaces.keys.single
        : null;
    explicit.clear();
    final meta = result == null
        ? null
        : AcpJson.objectField(AcpJson.meta(result), kA2uiExtensionId);
    if (meta != null &&
        meta.containsKey('messages') &&
        meta['messages'] is! List) {
      _invalid();
    }
    if (meta?['messages'] case final List wire) {
      _checkSize(wire);
      messages(wire);
    }
    var hasInline = false;
    for (final text in a2uiInlineUpdates(result)) {
      parse(text);
      hasInline = true;
    }
    if (!hasInline && inline != null) parse(inline);
    final structured = AcpJson.object(result?['structuredContent']);
    final target = meta?['structuredContentSurfaceId'] ?? implicitTarget;
    if (structured != null && target is String && !explicit.contains(target)) {
      next._surfaces[target]?._model = structured;
    }
    for (final surface in next.surfaces) {
      _checkSize([surface._model, surface._components]);
      surface._validate();
    }
    return next;
  }
}

/// A single A2UI Basic surface. No functions, scripts or network resources
/// are evaluated. Only explicit event context is sent after confirmation.
final class A2uiSurface {
  A2uiSurface._(this.id, this._model);

  /// Server-local identity for action dispatch.
  final String id;
  Object? _model;
  final _components = <String, AcpJsonMap>{};

  /// Validated component descriptor.
  AcpJsonMap component(String id) => _components[id] ?? _invalid();

  void _update(Object? items) {
    if (items is! List || items.length > _maxComponents) _invalid();
    for (final entry in items) {
      final node = AcpJson.object(entry) ?? _invalid();
      _components[_id(node['id'])] = node;
      if (_components.length > _maxComponents) _invalid();
    }
  }

  void _validate() {
    final seen = <String>{};
    void visit(String id, int depth) {
      if (depth > _maxDepth || !seen.add(id)) _invalid();
      final node = component(id);
      if (node.containsKey('@catalogId') &&
          node['@catalogId'] != a2uiBasicCatalog) {
        _invalid();
      }
      if (node.containsKey('@checks') || node.containsKey('checks')) _invalid();
      switch (node['component']) {
        case 'Column' || 'Row' || 'List':
          final children = node['children'];
          if (children is! List || children.length > _maxComponents) _invalid();
          for (final child in children) {
            visit(_id(child), depth + 1);
          }
        case 'Card' || 'Button':
          visit(_id(node['child']), depth + 1);
          if (node['component'] == 'Button') {
            final event =
                AcpJson.objectField(
                  AcpJson.object(node['action']) ?? _invalid(),
                  'event',
                ) ??
                _invalid();
            if (_id(event['name']).trim().isEmpty) _invalid();
            // Validate dynamic accessibility bindings before mounting the view.
            buttonLabel(id);
            if (event.containsKey('context') && event['context'] is! Map) {
              _invalid();
            }
            final context = AcpJson.objectField(event, 'context');
            if (context != null) {
              for (final field in context.values) {
                if (field is Map) resolve(field);
              }
            }
          }
        case 'Text' ||
            'Divider' ||
            'Icon' ||
            'TextField' ||
            'CheckBox' ||
            'ChoicePicker' ||
            'Slider':
          if (node['component'] == 'Slider' &&
              node.containsKey('steps') &&
              (AcpJson.integer(node, 'steps') ?? 0) <= 0) {
            _invalid();
          }
          if (node['component'] == 'TextField' &&
              !const {
                null,
                'shortText',
                'longText',
                'number',
                'email',
                'tel',
              }.contains(node['variant'])) {
            _invalid();
          }
          if (node['component'] == 'ChoicePicker') {
            final options = node['options'];
            if (options is! List ||
                options.length > 32 ||
                options.any(
                  (o) =>
                      o is! Map ||
                      o['value'] is! String ||
                      o['label'] is! String,
                )) {
              _invalid();
            }
          }
        default:
          _invalid();
      }
      for (final key in ['text', 'label', 'value', 'name', 'enabled']) {
        if (node[key] is Map) {
          resolve(node[key]);
        }
      }
    }

    visit('root', 0);
  }

  /// Returns the writable JSON Pointer of a bound control.
  String? binding(Object? expression) {
    if (expression is! Map) return null;
    if (expression.containsKey('@call') || expression.containsKey('call')) {
      _invalid();
    }
    final path = expression['@path'] ?? expression['path'];
    return path is String ? path : null;
  }

  /// Resolves a primitive literal or reads a path within this surface only.
  Object? resolve(Object? expression) {
    if (expression is! Map) return expression;
    final path = binding(expression) ?? _invalid();
    var value = _model;
    for (final key in _segments(path)) {
      if (value is Map) {
        value = value[key];
      } else if (value is List) {
        final index = int.tryParse(key);
        if (index == null || index < 0 || index >= value.length) return null;
        value = value[index];
      } else {
        return null;
      }
    }
    return value;
  }

  /// Edits local state without updating the transcript or the model prompt.
  void write(String path, Object? value) {
    final updated = _replace(_model, _segments(path), 0, value);
    _checkSize(updated);
    _model = updated;
  }

  /// Prefer the supplied accessible name. Let Flutter announce visible
  /// button text, falling back to the event name for an unlabeled icon.
  String? buttonLabel(String id) {
    String? label(AcpJsonMap node) {
      final attributes = AcpJson.objectField(node, '@accessibility');
      final value = resolve(attributes?['label']);
      return value is String && value.trim().isNotEmpty ? value.trim() : null;
    }

    final button = component(id);
    final explicit = label(button);
    if (explicit != null) return explicit;
    final child = component(_id(button['child']));
    if (child['component'] != 'Icon') return null;
    final action = AcpJson.objectField(button, 'action') ?? _invalid();
    final event = AcpJson.objectField(action, 'event') ?? _invalid();
    return label(child) ?? _id(event['name']);
  }

  /// Resolves only the explicitly selected fields for an a2ui_action request.
  AcpJsonMap action(String componentId) {
    final action =
        AcpJson.object(component(componentId)['action']) ?? _invalid();
    final event = AcpJson.objectField(action, 'event') ?? _invalid();
    final context =
        AcpJson.objectField(event, 'context') ?? const <String, Object?>{};
    final values = <String, Object?>{};
    var size = 0;
    for (final entry in context.entries) {
      final value = resolve(entry.value);
      size += jsonEncode(value).length + entry.key.length;
      if (size > 16384) _invalid();
      values[entry.key] = value;
    }
    return {
      'name': _id(event['name']),
      'surfaceId': id,
      'sourceComponentId': componentId,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
      'context': values,
    };
  }
}
