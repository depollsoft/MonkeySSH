import 'dart:async';

import 'package:drift/drift.dart' as drift;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../data/database/database.dart';
import '../../data/repositories/snippet_repository.dart';
import '../../domain/models/snippet_key_tokens.dart';
import '../../domain/models/snippet_variables.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/telemetry_service.dart';
import '../widgets/brand_error_state.dart';
import '../widgets/snippet_folder_dialog.dart';
import '../widgets/snippet_key_sender.dart';
import '../widgets/system_vertical_bar.dart';
import '../widgets/unsaved_changes_guard.dart';
import '../widgets/workspace_form.dart';

typedef _SnippetEditDraft = ({
  String name,
  String command,
  String description,
  int? selectedFolderId,
});

const _createFolderDropdownValue = -1;

/// Initial values used when creating a new snippet draft.
@immutable
class SnippetEditPrefill {
  /// Creates initial snippet editor values.
  const SnippetEditPrefill({
    this.name,
    this.command,
    this.description,
    this.folderId,
  });

  /// Initial snippet name.
  final String? name;

  /// Initial command content.
  final String? command;

  /// Initial snippet description.
  final String? description;

  /// Initial folder selection.
  final int? folderId;
}

/// Screen for adding or editing a snippet.
class SnippetEditScreen extends ConsumerStatefulWidget {
  /// Creates a new [SnippetEditScreen].
  const SnippetEditScreen({
    this.snippetId,
    this.prefill = const SnippetEditPrefill(),
    super.key,
  });

  /// The snippet ID to edit, or null for a new snippet.
  final int? snippetId;

  /// Initial values for a new snippet draft.
  final SnippetEditPrefill prefill;

  @override
  ConsumerState<SnippetEditScreen> createState() => _SnippetEditScreenState();
}

class _SnippetEditScreenState extends ConsumerState<SnippetEditScreen> {
  final _formKey = GlobalKey<FormState>();
  final _nameController = TextEditingController();
  final _contentController = TextEditingController();
  final _descriptionController = TextEditingController();

  bool _isLoading = false;
  String? _loadError;
  bool _canRetryLoad = false;
  Snippet? _existingSnippet;
  int? _selectedFolderId;
  int _folderDropdownRevision = 0;
  List<SnippetFolder> _folders = [];
  _SnippetEditDraft? _initialDraft;
  late final Future<bool> _keyTokensReady;

  @override
  void initState() {
    super.initState();
    _keyTokensReady = _upgradeStoredSnippetsForKeyTokens();
    unawaited(_loadFolders());
    if (widget.snippetId != null) {
      unawaited(_loadSnippet());
    } else {
      _applyPrefill(widget.prefill);
      _initialDraft = _currentDraft();
    }
  }

  void _applyPrefill(SnippetEditPrefill prefill) {
    _nameController.text = prefill.name ?? '';
    _contentController.text = prefill.command ?? '';
    _descriptionController.text = prefill.description ?? '';
    _selectedFolderId = prefill.folderId;
  }

  Future<void> _loadFolders() async {
    final folders = await ref.read(snippetRepositoryProvider).getAllFolders();
    if (mounted) {
      setState(() {
        _folders = folders;
        _folderDropdownRevision += 1;
      });
    }
  }

  /// Startup escapes `{key:...}` in snippets saved before key tokens
  /// existed, once. If that failed, it is finished here before this editor
  /// reads or writes a snippet: the retry on the next launch escapes every
  /// stored snippet, and would turn one saved now into plain text. Returns
  /// whether stored snippets are ready.
  Future<bool> _upgradeStoredSnippetsForKeyTokens() async {
    final repository = ref.read(snippetRepositoryProvider);
    try {
      if (await repository.keyTokensReady()) {
        return true;
      }
      await repository.escapeLegacyKeyTokens();
      return true;
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'snippets',
        'key_token_escape_failed',
        fields: {'errorType': error.runtimeType, 'inEditor': true},
      );
      return false;
    }
  }

  Future<void> _loadSnippet() async {
    setState(() {
      _isLoading = true;
      _loadError = null;
      _canRetryLoad = false;
    });
    // An old snippet must load as the upgrade rewrote it, or saving it would
    // turn its text into key presses.
    await _keyTokensReady;
    if (!mounted) return;
    try {
      final snippet = await ref
          .read(snippetRepositoryProvider)
          .getById(widget.snippetId!);
      if (!mounted) return;
      if (snippet == null) {
        _loadError = 'Snippet not found.';
        _canRetryLoad = false;
        return;
      }
      _existingSnippet = snippet;
      _nameController.text = snippet.name;
      _contentController.text = snippet.command;
      _descriptionController.text = snippet.description ?? '';
      _selectedFolderId = snippet.folderId;
      _initialDraft = _currentDraft();
    } on Object {
      if (mounted) {
        _loadError = 'Could not load snippet. Try again.';
        _canRetryLoad = true;
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  void dispose() {
    _nameController.dispose();
    _contentController.dispose();
    _descriptionController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isEditing = widget.snippetId != null;

    return UnsavedChangesGuard(
      hasUnsavedChanges: _hasUnsavedChanges,
      child: Scaffold(
        appBar: VerticalBarAppBar(
          AppBar(
            title: Text(isEditing ? 'Edit Snippet' : 'Add Snippet'),
            actions: [
              IconButton(
                icon: const Icon(Icons.help_outline),
                onPressed: _showVariablesHelp,
                tooltip: 'Snippet syntax',
              ),
            ],
          ),
        ),
        body: SafeArea(
          top: false,
          bottom: false,
          child: _isLoading
              ? const Center(child: CircularProgressIndicator())
              : _loadError != null
              ? BrandErrorState(
                  title: _canRetryLoad
                      ? 'couldn’t load snippet'
                      : 'snippet not found',
                  message: _loadError,
                  onRetry: _canRetryLoad
                      ? () => unawaited(_loadSnippet())
                      : null,
                )
              : Form(
                  key: _formKey,
                  onChanged: () => setState(() {}),
                  child: WorkspaceForm(
                    actions: [
                      FilledButton.icon(
                        onPressed: _saveSnippet,
                        icon: const Icon(Icons.save),
                        label: Text(isEditing ? 'Save Changes' : 'Add Snippet'),
                      ),
                    ],
                    children: [
                      WorkspaceFieldGroup(
                        children: [
                          TextFormField(
                            controller: _nameController,
                            decoration: const InputDecoration(
                              labelText: 'Name',
                              hintText: 'Restart Docker',
                            ),
                            textInputAction: TextInputAction.next,
                            validator: (value) {
                              if (value == null || value.isEmpty) {
                                return 'Please enter a name';
                              }
                              return null;
                            },
                          ),

                          TextFormField(
                            controller: _descriptionController,
                            decoration: const InputDecoration(
                              labelText: 'Description (optional)',
                              hintText: 'What this snippet does',
                            ),
                            textInputAction: TextInputAction.next,
                          ),

                          DropdownButtonFormField<int?>(
                            key: ValueKey(
                              'snippet-folder-$_selectedFolderId-'
                              '$_folderDropdownRevision-${_folders.length}',
                            ),
                            initialValue:
                                _folders.any(
                                  (folder) => folder.id == _selectedFolderId,
                                )
                                ? _selectedFolderId
                                : null,
                            decoration: const InputDecoration(
                              labelText: 'Folder (optional)',
                              prefixIcon: Icon(Icons.folder_outlined),
                            ),
                            items: [
                              const DropdownMenuItem<int?>(
                                child: Text('No folder'),
                              ),
                              ..._folders.map(
                                (folder) => DropdownMenuItem<int?>(
                                  value: folder.id,
                                  child: Text(folder.name),
                                ),
                              ),
                              const DropdownMenuItem<int?>(
                                value: _createFolderDropdownValue,
                                child: Text('Create folder...'),
                              ),
                            ],
                            onChanged: _handleFolderChanged,
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      WorkspaceFieldGroup(
                        children: [
                          TextFormField(
                            controller: _contentController,
                            decoration: const InputDecoration(
                              labelText: 'Command',
                              hintText: 'docker restart {{container}}',
                              alignLabelWithHint: true,
                            ),
                            minLines: 3,
                            maxLines: 6,
                            style: FluttyTheme.monoStyle.copyWith(fontSize: 14),
                            // Token errors show as the command is typed, like the
                            // notes under it, not only on Save.
                            autovalidateMode:
                                AutovalidateMode.onUserInteraction,
                            validator: (value) {
                              if (value == null || value.isEmpty) {
                                return 'Please enter a command';
                              }
                              final errors = parseSnippetKeySequence(value)
                                  .errors;
                              return errors.isEmpty ? null : errors.first;
                            },
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text.rich(
                        _withCode(
                          'Use `{{variable}}` placeholders, such as '
                          '`{{container}}`. Press keys with `{key:esc}`, '
                          '`{key:ctrl+c}` or `{key:shift+tab}`, and pause with '
                          '`{delay:100}`.',
                        ),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                      for (final warning in snippetEditorWarnings(
                        parseSnippetKeySequence(_contentController.text),
                      )) ...[
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Row(
                            key: const ValueKey('snippet-key-token-warning'),
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.info_outline_rounded,
                                size: 16,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text.rich(
                                  _withTokensInMono(warning),
                                  style: Theme.of(context).textTheme.bodySmall
                                      ?.copyWith(
                                        color: Theme.of(context)
                                            .colorScheme
                                            .onSurfaceVariant,
                                      ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                      const SizedBox(height: 24),

                      // Variable preview
                      _buildVariablePreview(),
                    ],
                  ),
                ),
        ),
      ),
    );
  }

  bool get _hasUnsavedChanges {
    final initialDraft = _initialDraft;
    return initialDraft != null && _currentDraft() != initialDraft;
  }

  _SnippetEditDraft _currentDraft() => (
    name: _nameController.text,
    command: _contentController.text,
    description: _descriptionController.text,
    selectedFolderId: _selectedFolderId,
  );

  void _handleFolderChanged(int? value) {
    if (value == _createFolderDropdownValue) {
      unawaited(_createFolderFromDropdown());
      return;
    }
    setState(() => _selectedFolderId = value);
  }

  Future<void> _createFolderFromDropdown() async {
    setState(() => _folderDropdownRevision += 1);
    final name = await showCreateSnippetFolderDialog(context);
    if (name == null || !mounted) {
      if (mounted) {
        setState(() => _folderDropdownRevision += 1);
      }
      return;
    }

    try {
      final repo = ref.read(snippetRepositoryProvider);
      final folderId = await repo.insertFolder(
        SnippetFoldersCompanion.insert(name: name),
      );
      final folders = await repo.getAllFolders();
      if (!mounted) {
        return;
      }
      setState(() {
        _folders = folders;
        _selectedFolderId = folderId;
        _folderDropdownRevision += 1;
      });
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Created folder "$name"')));
    } on Exception catch (e) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: e,
          library: 'snippets',
          context: ErrorDescription('while creating a snippet folder'),
        ),
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not create folder. Try again.')),
        );
        setState(() => _folderDropdownRevision += 1);
      }
    }
  }

  void _closeWithoutUnsavedPrompt(SnackBar snackBar) {
    setState(() {
      _initialDraft = _currentDraft();
      _isLoading = false;
    });
    schedulePopWithSnackBar(context, snackBar);
  }

  Widget _buildVariablePreview() {
    final content = _contentController.text;
    final variables = extractSnippetVariables(content);

    if (variables.isEmpty) {
      return const SizedBox.shrink();
    }

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Variables', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: variables
                  .map(
                    (v) => Chip(
                      label: Text(v),
                      visualDensity: VisualDensity.compact,
                    ),
                  )
                  .toList(),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _saveSnippet() async {
    if (!_formKey.currentState!.validate()) return;

    setState(() => _isLoading = true);
    var didScheduleClose = false;

    try {
      if (!await _keyTokensReady) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Could not save: stored snippets could not be updated for '
                'key tokens. Restart MonkeySSH and try again.',
              ),
            ),
          );
        }
        return;
      }
      final repo = ref.read(snippetRepositoryProvider);
      final description = _descriptionController.text.isEmpty
          ? null
          : _descriptionController.text;

      if (widget.snippetId != null && _existingSnippet != null) {
        // Update existing snippet
        await repo.update(
          _existingSnippet!.copyWith(
            name: _nameController.text,
            command: _contentController.text,
            description: drift.Value(description),
            folderId: drift.Value(_selectedFolderId),
          ),
        );
      } else {
        // Create new snippet
        await repo.insert(
          SnippetsCompanion.insert(
            name: _nameController.text,
            command: _contentController.text,
            description: drift.Value(description),
            folderId: drift.Value(_selectedFolderId),
          ),
        );
        unawaited(
          ref
              .read(telemetryServiceProvider)
              .logSnippetCreated(
                method: widget.prefill.command == null
                    ? 'manual'
                    : 'from_terminal',
              ),
        );
      }

      if (mounted) {
        didScheduleClose = true;
        _closeWithoutUnsavedPrompt(
          SnackBar(
            content: Text(
              widget.snippetId != null ? 'Snippet updated' : 'Snippet added',
            ),
          ),
        );
      }
    } on Exception catch (e) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: e,
          library: 'snippets',
          context: ErrorDescription('while saving a snippet'),
        ),
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not save snippet. Try again.')),
        );
      }
    } finally {
      if (mounted && !didScheduleClose) setState(() => _isLoading = false);
    }
  }

  void _showVariablesHelp() {
    showDialog<void>(
      context: context,
      builder: (context) {
        final theme = Theme.of(context);
        // In-screen section headers are lowercase display mono.
        final heading = FluttyTheme.displayMono(
          fontSize: 13,
          color: theme.colorScheme.onSurface,
          letterSpacing: 0,
        );
        Widget code(String text) => Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(text, style: FluttyTheme.monoStyle),
        );
        return AlertDialog(
          title: const Text('Snippet Syntax'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('variables', style: heading),
                const SizedBox(height: 8),
                Text.rich(
                  _withCode(
                    'Use `{{variable}}` to create a placeholder. You fill in '
                    'its value when you run the snippet.',
                  ),
                ),
                const SizedBox(height: 4),
                code('ssh {{user}}@{{host}}'),
                code('tail -f {{log_file}}'),
                code('docker restart {{container}}'),
                code('git pull && {{restart_command}}'),
                const SizedBox(height: 24),
                Text('keys and pauses', style: heading),
                const SizedBox(height: 8),
                Text.rich(
                  _withCode(
                    'In the terminal, `{key:name}` presses a key and '
                    '`{delay:N}` waits N milliseconds (up to 5000).',
                  ),
                ),
                const SizedBox(height: 4),
                code('{key:esc}{key:esc}'),
                code('{key:ctrl+c}'),
                code('{key:shift+tab}'),
                code('{key:esc}:wq{key:enter}'),
                const SizedBox(height: 16),
                const Text('Key names:'),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 12,
                  runSpacing: 4,
                  children: [
                    for (final key in _helpKeyNames)
                      Text(key, style: FluttyTheme.monoStyle),
                  ],
                ),
                const SizedBox(height: 8),
                Text.rich(
                  _withCode(
                    'Or one character, such as `a`, `/` or `?`. Put `ctrl+`, '
                    '`alt+` or `shift+` in front. A shifted symbol such as '
                    '`?` or `+` adds Shift itself, and so does a capital '
                    'letter on its own.',
                  ),
                ),
                const SizedBox(height: 16),
                Text.rich(
                  _withCode(
                    // A word joiner keeps `$` and `{key:1}` on one line.
                    r'Write `\{key:esc}` to type a token as text. A token '
                    'right after `\$`, as in `\$\u2060{key:1}`, is always '
                    'text.',
                  ),
                ),
                const SizedBox(height: 8),
                const Text(
                  'A sequence stops if the connection drops or you switch '
                  'windows. Snippets with keys do not work in native chat.',
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Got it'),
            ),
          ],
        );
      },
    );
  }
}

const _helpKeyNames = [
  'esc',
  'tab',
  'enter',
  'backspace',
  'delete',
  'insert',
  'space',
  'up',
  'down',
  'left',
  'right',
  'home',
  'end',
  'pageup',
  'pagedown',
  'f1-f12',
];

final _codeStyle = TextStyle(fontFamily: FluttyTheme.monoStyle.fontFamily);

/// [text] as spans, with the runs between backticks set in mono at the
/// surrounding size: literal syntax such as `{key:esc}` reads as machine
/// text.
TextSpan _withCode(String text) => TextSpan(
  children: [
    for (final (index, part) in text.split('`').indexed)
      if (part.isNotEmpty)
        TextSpan(text: part, style: index.isOdd ? _codeStyle : null),
  ],
);

final _quotedToken = RegExp(r'\\?\$?\{(?:key|delay):[^{}\s]+\}');

/// [text], an editor note that quotes tokens, with the tokens in mono.
TextSpan _withTokensInMono(String text) {
  final spans = <TextSpan>[];
  var cursor = 0;
  for (final match in _quotedToken.allMatches(text)) {
    if (match.start > cursor) {
      spans.add(TextSpan(text: text.substring(cursor, match.start)));
    }
    spans.add(TextSpan(text: match.group(0), style: _codeStyle));
    cursor = match.end;
  }
  if (cursor < text.length) {
    spans.add(TextSpan(text: text.substring(cursor)));
  }
  return TextSpan(children: spans);
}
