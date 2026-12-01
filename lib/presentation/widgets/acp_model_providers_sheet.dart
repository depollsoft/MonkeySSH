/// Lets the user route a native agent's model traffic through their own
/// endpoint (unstable `providers/list`, `providers/set`, and
/// `providers/disable`).
///
/// Agents keep this setting only while their process runs, so it is saved
/// per host and agent and sent again to each new agent process. Base URLs
/// and header values are shown here only; they are never logged.
library;

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_mcp_server.dart';
import '../../domain/models/acp_model_provider_override.dart';
import '../../domain/models/acp_protocol.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/services/acp_model_provider_store.dart';
import '../../domain/services/acp_session_manager.dart';

/// Human name for an API protocol key, or `null` for one MonkeySSH does not
/// know (the key is then shown as is).
String? acpModelProtocolName(String apiType) => switch (apiType) {
  'anthropic' => 'Anthropic',
  'openai' => 'OpenAI',
  'azure' => 'Azure',
  'vertex' => 'Google Vertex AI',
  'bedrock' => 'Amazon Bedrock',
  _ => null,
};

/// Opens the model provider settings for [sessionKey]'s agent.
///
/// [onStartNewChat] is offered after a change, since running sessions may
/// keep the routing they started with.
Future<void> showAcpModelProvidersSheet(
  BuildContext context, {
  required AcpSessionKey sessionKey,
  required String providerLabel,
  VoidCallback? onStartNewChat,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (sheetContext) => Padding(
    padding: EdgeInsets.only(
      bottom: MediaQuery.viewInsetsOf(sheetContext).bottom,
    ),
    child: AcpModelProvidersPanel(
      sessionKey: sessionKey,
      providerLabel: providerLabel,
      onStartNewChat: onStartNewChat == null
          ? null
          : () {
              Navigator.of(sheetContext).pop();
              onStartNewChat();
            },
    ),
  ),
);

/// Lists the agent's model providers and edits one at a time.
class AcpModelProvidersPanel extends ConsumerStatefulWidget {
  /// Creates the panel.
  const AcpModelProvidersPanel({
    required this.sessionKey,
    required this.providerLabel,
    this.onStartNewChat,
    super.key,
  });

  /// Session whose agent is configured.
  final AcpSessionKey sessionKey;

  /// Agent name for the heading.
  final String providerLabel;

  /// Starts a new chat with the same agent, when offered.
  final VoidCallback? onStartNewChat;

  @override
  ConsumerState<AcpModelProvidersPanel> createState() =>
      _AcpModelProvidersPanelState();
}

typedef _Loaded = ({
  List<AcpProviderInfo> providers,
  Map<String, AcpModelProviderOverride> saved,
});

class _AcpModelProvidersPanelState
    extends ConsumerState<AcpModelProvidersPanel> {
  late Future<_Loaded> _loading;
  AcpProviderInfo? _editing;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _loading = _load();
  }

  Future<_Loaded> _load() async {
    final manager = ref.read(acpSessionManagerProvider);
    final providers = await manager.listModelProviders(widget.sessionKey);
    final saved = await manager.savedModelProviders(widget.sessionKey);
    return (
      providers: providers,
      saved: {for (final entry in saved) entry.providerId: entry},
    );
  }

  void _finishEdit(String? notice) => setState(() {
    _editing = null;
    _notice = notice;
    if (notice != null) _loading = _load();
  });

  @override
  Widget build(BuildContext context) => FutureBuilder<_Loaded>(
    future: _loading,
    builder: (context, snapshot) {
      final theme = Theme.of(context);
      final muted = theme.textTheme.bodyMedium?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      );
      final heading = Padding(
        padding: const EdgeInsets.fromLTRB(
          FluttyTheme.spacingMd,
          FluttyTheme.spacingSm,
          FluttyTheme.spacingMd,
          FluttyTheme.spacingSm,
        ),
        child: Text('Model providers', style: theme.textTheme.titleMedium),
      );
      if (snapshot.hasError) {
        final error = snapshot.error;
        return _column([
          heading,
          Padding(
            padding: const EdgeInsets.all(FluttyTheme.spacingMd),
            child: Text(
              error is AcpModelProviderException
                  ? error.message
                  : 'Couldn’t load the model providers.',
              style: muted,
            ),
          ),
        ]);
      }
      final loaded = snapshot.data;
      if (loaded == null) {
        return _column([
          heading,
          const Padding(
            padding: EdgeInsets.all(FluttyTheme.spacingLg),
            child: Center(child: CircularProgressIndicator()),
          ),
        ]);
      }
      final editing = _editing;
      if (editing != null) {
        return AcpModelProviderEditor(
          sessionKey: widget.sessionKey,
          provider: editing,
          saved: loaded.saved[editing.providerId],
          onDone: _finishEdit,
        );
      }
      return _column([
        heading,
        if (_notice case final notice?)
          _NoticeBanner(message: notice, onStartNewChat: widget.onStartNewChat),
        if (loaded.providers.isEmpty)
          Padding(
            padding: const EdgeInsets.all(FluttyTheme.spacingMd),
            child: Text(
              '${widget.providerLabel} has no providers to configure.',
              style: muted,
            ),
          ),
        for (final provider in loaded.providers)
          _ProviderTile(
            provider: provider,
            saved: loaded.saved.containsKey(provider.providerId),
            onTap: () => setState(() {
              _editing = provider;
              _notice = null;
            }),
          ),
        Padding(
          padding: const EdgeInsets.all(FluttyTheme.spacingMd),
          child: Text(
            'Changes are saved on this device and sent each time '
            '${widget.providerLabel} starts on this host.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ]);
    },
  );

  Widget _column(List<Widget> children) => SafeArea(
    top: false,
    child: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    ),
  );
}

/// Title for a provider: the human name of the protocol it uses, falling
/// back to its id when there is nothing readable.
String _providerTitle(AcpProviderInfo provider) {
  final current = provider.current;
  if (current != null) {
    return acpModelProtocolName(current.apiType) ?? provider.providerId;
  }
  final names = {
    for (final type in provider.supported) ?acpModelProtocolName(type),
  };
  return names.length == 1 ? names.single : provider.providerId;
}

String _protocolList(List<String> types) =>
    [for (final type in types) acpModelProtocolName(type) ?? type].join(', ');

class _ProviderTile extends StatelessWidget {
  const _ProviderTile({
    required this.provider,
    required this.saved,
    required this.onTap,
  });

  final AcpProviderInfo provider;
  final bool saved;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mutedColor = theme.colorScheme.onSurfaceVariant;
    final muted = theme.textTheme.bodySmall?.copyWith(color: mutedColor);
    final mono = FluttyTheme.monoStyle.copyWith(
      fontSize: muted?.fontSize,
      color: mutedColor,
    );
    final title = _providerTitle(provider);
    final current = provider.current;
    final idIsTitle = title == provider.providerId;
    final tags = [if (provider.required) 'Required', if (saved) 'Saved'];
    return ListTile(
      onTap: onTap,
      leading: const Icon(Icons.hub_outlined),
      title: Text(
        title,
        style: idIsTitle ? FluttyTheme.monoStyle : null,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text.rich(
            TextSpan(
              children: [
                if (!idIsTitle) ...[
                  TextSpan(text: provider.providerId, style: mono),
                  const TextSpan(text: ' · '),
                ],
                if (current == null)
                  const TextSpan(text: 'Off')
                else
                  TextSpan(text: current.baseUrl, style: mono),
              ],
            ),
            style: muted,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          if (provider.supported.isNotEmpty)
            Text('Supports ${_protocolList(provider.supported)}', style: muted),
          if (tags.isNotEmpty) Text(tags.join(' · '), style: muted),
        ],
      ),
      trailing: const Icon(Icons.chevron_right),
    );
  }
}

class _NoticeBanner extends StatelessWidget {
  const _NoticeBanner({required this.message, this.onStartNewChat});

  final String message;
  final VoidCallback? onStartNewChat;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: FluttyTheme.spacingMd),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            FluttyTheme.spacingMd,
            FluttyTheme.spacingSm,
            FluttyTheme.spacingSm,
            FluttyTheme.spacingSm,
          ),
          child: Row(
            children: [
              Expanded(child: Text(message)),
              if (onStartNewChat != null)
                TextButton(
                  onPressed: onStartNewChat,
                  child: const Text('New chat'),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _HeaderDraft {
  _HeaderDraft({String name = '', String value = ''})
    : name = TextEditingController(text: name),
      value = TextEditingController(text: value);

  final TextEditingController name;
  final TextEditingController value;
  bool revealed = false;

  void dispose() {
    name.dispose();
    value.dispose();
  }
}

/// Edits one provider: API type, base URL, and headers, or turns it off.
class AcpModelProviderEditor extends ConsumerStatefulWidget {
  /// Creates the editor.
  const AcpModelProviderEditor({
    required this.sessionKey,
    required this.provider,
    required this.onDone,
    this.saved,
    super.key,
  });

  /// Session whose agent is configured.
  final AcpSessionKey sessionKey;

  /// The provider being edited, as the agent listed it.
  final AcpProviderInfo provider;

  /// The setting saved for this provider, if any.
  final AcpModelProviderOverride? saved;

  /// Returns to the list, with a notice after a change.
  final ValueChanged<String?> onDone;

  @override
  ConsumerState<AcpModelProviderEditor> createState() =>
      _AcpModelProviderEditorState();
}

class _AcpModelProviderEditorState
    extends ConsumerState<AcpModelProviderEditor> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _baseUrl;
  late String _apiType;
  final List<_HeaderDraft> _headers = <_HeaderDraft>[];
  var _busy = false;
  String? _error;

  List<String> get _supported => widget.provider.supported;

  @override
  void initState() {
    super.initState();
    final saved = widget.saved;
    final routed = saved != null && !saved.disabled ? saved : null;
    final current = widget.provider.current;
    _apiType =
        routed?.apiType ??
        current?.apiType ??
        (_supported.isEmpty ? '' : _supported.first);
    _baseUrl = TextEditingController(
      text: routed?.baseUrl ?? current?.baseUrl ?? '',
    );
    for (final header in routed?.headers ?? const <AcpMcpNameValue>[]) {
      _headers.add(_HeaderDraft(name: header.name, value: header.value));
    }
  }

  @override
  void dispose() {
    _baseUrl.dispose();
    for (final draft in _headers) {
      draft.dispose();
    }
    super.dispose();
  }

  Future<void> _run(
    Future<void> Function() action, {
    required String notice,
  }) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
      if (mounted) widget.onDone(notice);
    } on AcpModelProviderException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on Object {
      if (mounted) setState(() => _error = 'Couldn’t save this provider.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final override = AcpModelProviderOverride.route(
      providerId: widget.provider.providerId,
      apiType: _apiType,
      baseUrl: _baseUrl.text.trim(),
      headers: [
        for (final draft in _headers)
          if (draft.name.text.trim().isNotEmpty || draft.value.text.isNotEmpty)
            AcpMcpNameValue(
              name: draft.name.text.trim(),
              value: draft.value.text,
            ),
      ],
    );
    final error = AcpModelProviderValidation.override(
      override,
      supported: _supported,
    );
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    await _run(
      () => ref
          .read(acpSessionManagerProvider)
          .saveModelProvider(widget.sessionKey, override),
      notice: 'Saved. New chats use it; this one may keep its provider.',
    );
  }

  Future<void> _turnOff() => _run(
    () => ref
        .read(acpSessionManagerProvider)
        .saveModelProvider(
          widget.sessionKey,
          AcpModelProviderOverride.disabled(widget.provider.providerId),
        ),
    notice: 'Turned off. New chats start without it.',
  );

  Future<void> _forget() => _run(
    () => ref
        .read(acpSessionManagerProvider)
        .forgetModelProvider(widget.sessionKey, widget.provider.providerId),
    notice: 'Forgotten. New chats use the agent’s own setting.',
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurfaceVariant,
    );
    final provider = widget.provider;
    final title = _providerTitle(provider);
    final saved = widget.saved;
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(
          FluttyTheme.spacingMd,
          0,
          FluttyTheme.spacingMd,
          FluttyTheme.spacingMd,
        ),
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  IconButton(
                    tooltip: 'Back',
                    icon: const Icon(Icons.arrow_back),
                    onPressed: _busy ? null : () => widget.onDone(null),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: title == provider.providerId
                              ? FluttyTheme.monoStyle
                              : theme.textTheme.titleMedium,
                          overflow: TextOverflow.ellipsis,
                        ),
                        if (title != provider.providerId)
                          Text(
                            provider.providerId,
                            style: FluttyTheme.monoStyle.copyWith(
                              fontSize: muted?.fontSize,
                              color: scheme.onSurfaceVariant,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                      ],
                    ),
                  ),
                ],
              ),
              if (saved?.hasUnreadableSecrets ?? false) ...[
                const SizedBox(height: FluttyTheme.spacingSm),
                Text(
                  'Saved header values couldn’t be read on this device. '
                  'Enter them again and save.',
                  style: muted?.copyWith(color: scheme.error),
                ),
              ],
              const SizedBox(height: FluttyTheme.spacingMd),
              _apiTypeField(muted),
              const SizedBox(height: FluttyTheme.spacingMd),
              TextFormField(
                key: const ValueKey('model-provider-base-url'),
                controller: _baseUrl,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: TextInputType.url,
                style: FluttyTheme.monoStyle,
                decoration: const InputDecoration(
                  labelText: 'Base URL',
                  hintText: 'https://gateway.example.com/v1',
                  helperText:
                      'http:// works only for localhost or a private address.',
                ),
                validator: (value) =>
                    AcpModelProviderValidation.baseUrl(value ?? ''),
              ),
              const SizedBox(height: FluttyTheme.spacingLg),
              _headersEditor(theme),
              const SizedBox(height: FluttyTheme.spacingSm),
              Text(
                'Header values are usually keys. They are encrypted on this '
                'device and sent only to this agent.',
                style: muted,
              ),
              if (_error != null) ...[
                const SizedBox(height: FluttyTheme.spacingSm),
                Text(_error!, style: muted?.copyWith(color: scheme.error)),
              ],
              const SizedBox(height: FluttyTheme.spacingLg),
              FilledButton(
                onPressed: _busy ? null : () => unawaited(_save()),
                child: const Text('Save'),
              ),
              if (!provider.required && provider.current != null)
                TextButton(
                  onPressed: _busy ? null : () => unawaited(_turnOff()),
                  child: const Text('Turn off'),
                ),
              if (saved != null)
                TextButton(
                  onPressed: _busy ? null : () => unawaited(_forget()),
                  child: const Text('Forget saved setting'),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _apiTypeField(TextStyle? muted) {
    if (_supported.isEmpty) {
      return TextFormField(
        key: const ValueKey('model-provider-api-type'),
        initialValue: _apiType,
        autocorrect: false,
        enableSuggestions: false,
        style: FluttyTheme.monoStyle,
        decoration: const InputDecoration(labelText: 'API type'),
        onChanged: (value) => _apiType = value.trim(),
        validator: (value) =>
            AcpModelProviderValidation.apiType(value ?? '', const []),
      );
    }
    final mono = FluttyTheme.monoStyle.copyWith(
      fontSize: muted?.fontSize,
      color: muted?.color,
    );
    return DropdownButtonFormField<String>(
      key: const ValueKey('model-provider-api-type'),
      initialValue: _supported.contains(_apiType) ? _apiType : null,
      isExpanded: true,
      decoration: const InputDecoration(labelText: 'API type'),
      items: [
        for (final type in _supported)
          DropdownMenuItem<String>(
            value: type,
            child: switch (acpModelProtocolName(type)) {
              final name? => Text.rich(
                TextSpan(
                  children: [
                    TextSpan(text: name),
                    TextSpan(text: ' · $type', style: mono),
                  ],
                ),
                overflow: TextOverflow.ellipsis,
              ),
              null => Text(type, style: FluttyTheme.monoStyle),
            },
          ),
      ],
      onChanged: _busy
          ? null
          : (value) {
              if (value != null) setState(() => _apiType = value);
            },
      validator: (value) =>
          AcpModelProviderValidation.apiType(value ?? '', _supported),
    );
  }

  Widget _headersEditor(ThemeData theme) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Row(
        children: [
          Expanded(child: Text('Headers', style: theme.textTheme.labelLarge)),
          TextButton.icon(
            style: TextButton.styleFrom(
              foregroundColor: theme.colorScheme.onSurfaceVariant,
            ),
            onPressed: _headers.length >= kAcpModelProviderMaxHeaders
                ? null
                : () => setState(() => _headers.add(_HeaderDraft())),
            icon: const Icon(Icons.add, size: 18),
            label: const Text('Add header'),
          ),
        ],
      ),
      for (final (index, draft) in _headers.indexed)
        Padding(
          key: ObjectKey(draft),
          padding: const EdgeInsets.only(top: FluttyTheme.spacingSm),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 2,
                child: TextFormField(
                  controller: draft.name,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: FluttyTheme.monoStyle,
                  decoration: const InputDecoration(
                    labelText: 'Name',
                    hintText: 'Authorization',
                  ),
                  validator: (value) =>
                      AcpMcpServerValidation.headerName(value ?? ''),
                ),
              ),
              const SizedBox(width: FluttyTheme.spacingSm),
              Expanded(
                flex: 3,
                child: TextFormField(
                  controller: draft.value,
                  autocorrect: false,
                  enableSuggestions: false,
                  obscureText: !draft.revealed,
                  style: FluttyTheme.monoStyle,
                  decoration: InputDecoration(
                    labelText: 'Value',
                    suffixIcon: IconButton(
                      tooltip: draft.revealed ? 'Hide value' : 'Show value',
                      icon: Icon(
                        draft.revealed
                            ? Icons.visibility_off_outlined
                            : Icons.visibility_outlined,
                      ),
                      onPressed: () =>
                          setState(() => draft.revealed = !draft.revealed),
                    ),
                  ),
                  validator: (value) => AcpMcpServerValidation.secretValue(
                    value ?? '',
                    header: true,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Remove header',
                icon: const Icon(Icons.close),
                onPressed: () {
                  setState(() => _headers.removeAt(index));
                  WidgetsBinding.instance.addPostFrameCallback(
                    (_) => draft.dispose(),
                  );
                },
              ),
            ],
          ),
        ),
    ],
  );
}
