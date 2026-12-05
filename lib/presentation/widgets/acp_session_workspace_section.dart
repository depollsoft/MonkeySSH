/// Per-session workspace choices in the new-session sheet: which configured
/// MCP servers to attach and which additional directories to share.
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_mcp_server.dart';
import '../../domain/models/acp_protocol.dart';
import '../../domain/models/acp_session_workspace.dart';
import '../../domain/models/terminal_theme.dart';
import '../screens/acp_mcp_servers_screen.dart';

/// Holds the MCP server selection and additional-directory drafts for one
/// session launch.
class AcpSessionWorkspaceController extends ChangeNotifier {
  /// Creates a controller that loads servers through [loadServers].
  AcpSessionWorkspaceController({required this.loadServers});

  /// Loads the configured MCP servers.
  final Future<List<AcpMcpServerConfig>> Function() loadServers;

  List<AcpMcpServerConfig> _servers = const <AcpMcpServerConfig>[];
  Set<String> _selected = <String>{};
  var _loaded = false;
  var _customized = false;
  var _fromRecent = false;
  var _disposed = false;
  final List<TextEditingController> _directories = <TextEditingController>[];
  TextEditingController? _lastAddedDirectory;

  /// Editable instructions for this workspace.
  final instructions = TextEditingController();
  AcpSystemPromptMode _systemPromptMode = AcpSystemPromptMode.append;
  int _instructionsRevision = 0;
  bool _instructionsEdited = false;
  bool _systemPromptModeExplicit = false;
  bool _savedSystemPromptModeKnown = true;

  /// Monotonic counter incremented whenever the user edits instructions,
  /// explicitly picks Append/Replace, or switches folders.
  int get instructionsRevision => _instructionsRevision;

  /// How workspace instructions apply to the agent's system prompt.
  AcpSystemPromptMode get systemPromptMode => _systemPromptMode;

  /// Whether the effective saved system-prompt mode for the current folder is
  /// known (or explicitly overridden by the user).
  bool get hasEffectiveSystemPromptMode =>
      _instructionsEdited ||
      _systemPromptModeExplicit ||
      _savedSystemPromptModeKnown;

  /// Selects how workspace instructions apply (`append` or `override`).
  void setSystemPromptMode(AcpSystemPromptMode mode) {
    if (_systemPromptMode == mode && _systemPromptModeExplicit) return;
    _instructionsRevision++;
    _systemPromptMode = mode;
    _systemPromptModeExplicit = true;
    _savedSystemPromptModeKnown = true;
    if (instructions.text.trim().isNotEmpty) {
      _instructionsEdited = true;
    }
    notifyListeners();
  }

  /// Marks the saved system-prompt mode for the current folder as unresolved
  /// (for example while resolving `~` or when the host is offline) so the
  /// selector does not display a misleading default.
  void markSavedSystemPromptModeUnknown({int? expectedRevision}) {
    if (_instructionsEdited || _systemPromptModeExplicit) return;
    if (expectedRevision != null && expectedRevision != _instructionsRevision) {
      return;
    }
    if (!_savedSystemPromptModeKnown) return;
    _savedSystemPromptModeKnown = false;
    notifyListeners();
  }

  /// Synchronizes the selector with the saved mode for the current folder
  /// without marking it as explicitly edited.
  void applySavedSystemPromptMode(
    AcpSystemPromptMode? mode, {
    int? expectedRevision,
  }) {
    if (_instructionsEdited || _systemPromptModeExplicit) return;
    if (expectedRevision != null && expectedRevision != _instructionsRevision) {
      return;
    }
    final next = mode ?? AcpSystemPromptMode.append;
    if (_systemPromptMode == next && _savedSystemPromptModeKnown) return;
    _systemPromptMode = next;
    _savedSystemPromptModeKnown = true;
    notifyListeners();
  }

  /// Applies saved workspace instructions loaded from local storage without
  /// marking them as newly edited.
  void applyLoadedInstructions(AcpWorkspaceInstructions entry) {
    instructions.text = entry.text;
    _systemPromptMode = entry.mode;
    _systemPromptModeExplicit = false;
    _savedSystemPromptModeKnown = true;
    notifyListeners();
  }

  /// Clears loaded instructions and resets the system-prompt mode to `append`
  /// without marking instructions as newly edited.
  void clearLoadedInstructions() {
    instructions.clear();
    _systemPromptMode = AcpSystemPromptMode.append;
    _systemPromptModeExplicit = false;
    _savedSystemPromptModeKnown = true;
    notifyListeners();
  }

  void _markInstructionsEdited() {
    final wasEdited = _instructionsEdited;
    _instructionsEdited = true;
    _instructionsRevision++;
    if (!wasEdited) notifyListeners();
  }

  /// Changes the target workspace without carrying a draft to another folder.
  void resetInstructions() {
    _instructionsRevision++;
    instructions.clear();
    _systemPromptMode = AcpSystemPromptMode.append;
    _instructionsEdited = false;
    _systemPromptModeExplicit = false;
    _savedSystemPromptModeKnown = true;
    notifyListeners();
  }

  /// Configured servers, in stored order.
  List<AcpMcpServerConfig> get servers => _servers;

  /// Whether the server list has loaded.
  bool get loaded => _loaded;

  /// Draft additional directories.
  List<TextEditingController> get directories =>
      List<TextEditingController>.unmodifiable(_directories);

  /// The directory draft the user just added, which takes focus.
  TextEditingController? get lastAddedDirectory => _lastAddedDirectory;

  /// Whether [serverId] is attached to this launch.
  bool isSelected(String serverId) => _selected.contains(serverId);

  /// Number of selected servers that exist.
  int get selectedCount =>
      _servers.where((server) => _selected.contains(server.id)).length;

  /// Loads (or reloads) the configured servers. Until the user changes the
  /// selection, it tracks the servers marked "use by default".
  Future<void> refresh() async {
    List<AcpMcpServerConfig> servers;
    try {
      servers = await loadServers();
    } on Object {
      servers = const <AcpMcpServerConfig>[];
    }
    if (_disposed) return;
    _servers = servers;
    final known = {for (final server in servers) server.id};
    _selected = _customized
        ? _selected.intersection(known)
        : {
            for (final server in servers)
              if (server.useByDefault) server.id,
          };
    _loaded = true;
    notifyListeners();
  }

  /// Attaches or detaches [serverId].
  void setSelected(String serverId, {required bool selected}) {
    _customized = true;
    if (selected) {
      _selected.add(serverId);
    } else {
      _selected.remove(serverId);
    }
    notifyListeners();
  }

  /// Adds an empty directory draft.
  void addDirectory() {
    if (_directories.length >= kAcpMaxAdditionalDirectories) return;
    final added = TextEditingController();
    _directories.add(added);
    _lastAddedDirectory = added;
    notifyListeners();
  }

  /// Removes the directory draft at [index].
  void removeDirectoryAt(int index) {
    final removed = _directories.removeAt(index);
    notifyListeners();
    WidgetsBinding.instance.addPostFrameCallback((_) => removed.dispose());
  }

  /// Loads the choices a recent session was last opened with.
  void applyRecent(AcpSessionWorkspaceOptions workspace) {
    final ids = workspace.mcpServerIds;
    _fromRecent = true;
    _customized = ids != null;
    _selected = ids == null
        ? {
            for (final server in _servers)
              if (server.useByDefault) server.id,
          }
        : ids.toSet();
    resetInstructions();
    if (workspace.systemPromptMode case final mode?) {
      _systemPromptMode = mode;
    }
    _replaceDirectories(workspace.additionalDirectories);
    notifyListeners();
  }

  /// Restores the defaults after a recent session's choices were applied.
  void clearRecent() {
    if (!_fromRecent) return;
    resetInstructions();
    _fromRecent = false;
    _customized = false;
    _selected = {
      for (final server in _servers)
        if (server.useByDefault) server.id,
    };
    _replaceDirectories(const <String>[]);
    notifyListeners();
  }

  void _replaceDirectories(List<String> paths) {
    final old = List<TextEditingController>.of(_directories);
    _directories
      ..clear()
      ..addAll([for (final path in paths) TextEditingController(text: path)]);
    if (old.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        for (final controller in old) {
          controller.dispose();
        }
      });
    }
  }

  /// The choices to launch with. Before the server list loads, an untouched
  /// selection is left unspecified so the configured defaults apply.
  AcpSessionWorkspaceOptions get options => AcpSessionWorkspaceOptions(
    instructions: _instructionsEdited ? instructions.text.trim() : null,
    systemPromptMode: _instructionsEdited || _systemPromptModeExplicit
        ? _systemPromptMode
        : null,
    mcpServerIds: _loaded
        ? [
            for (final server in _servers)
              if (_selected.contains(server.id)) server.id,
          ]
        : (_customized ? _selected.toList() : null),
    additionalDirectories: [
      for (final controller in _directories)
        if (controller.text.trim().isNotEmpty) controller.text.trim(),
    ],
  );

  @override
  void dispose() {
    _disposed = true;
    instructions.dispose();
    for (final controller in _directories) {
      controller.dispose();
    }
    super.dispose();
  }
}

/// Compact MCP server and additional-directory pickers for a session launch.
class AcpSessionWorkspaceSection extends StatelessWidget {
  /// Creates the section.
  const AcpSessionWorkspaceSection({
    required this.controller,
    this.loadInstructions,
    this.loadInstructionsEntry,
    this.supportsSystemPromptOverride = false,
    this.enabled = true,
    super.key,
  });

  /// Selection state.
  final AcpSessionWorkspaceController controller;

  /// Reads the saved instructions text for the currently selected host and
  /// folder. Prefer [loadInstructionsEntry] when available so the saved system
  /// prompt mode is restored alongside the text.
  final Future<String?> Function()? loadInstructions;

  /// Reads the saved instructions entry (text and system-prompt mode) for the
  /// currently selected host and folder.
  final Future<AcpWorkspaceInstructions?> Function()? loadInstructionsEntry;

  /// Whether the selected agent advertises `session.systemPrompt.mode.override`.
  final bool supportsSystemPromptOverride;

  /// Whether the controls accept input.
  final bool enabled;

  Future<void> _configure(BuildContext context) async {
    await openAcpMcpServersScreen(context);
    await controller.refresh();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge(<Listenable>[
      controller,
      controller.instructions,
    ]),
    builder: (context, _) {
      final theme = Theme.of(context);
      final servers = controller.servers;
      final directories = controller.directories;
      final String? serverDetail;
      if (!controller.loaded) {
        serverDetail = null;
      } else if (servers.isEmpty) {
        serverDetail = 'none';
      } else {
        serverDetail = '${controller.selectedCount} of ${servers.length}';
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: FluttyTheme.spacingSm),
          _HeaderRow(
            label: 'MCP servers',
            detail: serverDetail,
            action: _SecondaryAction(
              key: const ValueKey('acp-workspace-configure-mcp'),
              icon: servers.isEmpty ? Icons.add : Icons.tune,
              label: servers.isEmpty ? 'Set up' : 'Manage',
              onPressed: enabled ? () => unawaited(_configure(context)) : null,
            ),
          ),
          if (servers.isNotEmpty) ...[
            Wrap(
              spacing: FluttyTheme.spacingSm,
              runSpacing: FluttyTheme.spacingSm,
              children: [
                for (final server in servers)
                  FilterChip(
                    key: ValueKey('acp-workspace-mcp-${server.id}'),
                    label: Text(server.name, overflow: TextOverflow.ellipsis),
                    avatar: server.hasUnreadableSecrets
                        ? Icon(
                            Icons.warning_amber_rounded,
                            size: 16,
                            color: theme.colorScheme.error,
                          )
                        : null,
                    tooltip: server.hasUnreadableSecrets
                        ? 'Saved secrets need re-entering in Settings'
                        : '${server.transport.label} MCP server',
                    selected: controller.isSelected(server.id),
                    onSelected: enabled
                        ? (selected) => controller.setSelected(
                            server.id,
                            selected: selected,
                          )
                        : null,
                  ),
              ],
            ),
            const SizedBox(height: FluttyTheme.spacingSm),
          ],
          _HeaderRow(
            label: 'Additional directories',
            action: _SecondaryAction(
              key: const ValueKey('acp-workspace-add-directory'),
              icon: Icons.add,
              label: 'Add',
              onPressed:
                  enabled && directories.length < kAcpMaxAdditionalDirectories
                  ? controller.addDirectory
                  : null,
            ),
          ),
          for (final (index, directory) in directories.indexed)
            Padding(
              key: ObjectKey(directory),
              padding: const EdgeInsets.only(bottom: FluttyTheme.spacingSm),
              child: TextField(
                key: ValueKey('acp-workspace-directory-$index'),
                controller: directory,
                enabled: enabled,
                autofocus: identical(directory, controller.lastAddedDirectory),
                autocorrect: false,
                enableSuggestions: false,
                style: FluttyTheme.monoStyle,
                decoration: InputDecoration(
                  hintText: '~/shared-lib',
                  suffixIcon: IconButton(
                    tooltip: 'Remove directory',
                    icon: const Icon(Icons.close, size: 20),
                    onPressed: enabled
                        ? () => controller.removeDirectoryAt(index)
                        : null,
                  ),
                ),
              ),
            ),
          const SizedBox(height: FluttyTheme.spacingMd),
          Padding(
            padding: const EdgeInsets.only(bottom: FluttyTheme.spacingXs),
            child: Text(
              'Workspace instructions',
              style: Theme.of(context).textTheme.labelLarge,
            ),
          ),
          _InstructionsField(
            key: ObjectKey(controller.instructions),
            controller: controller,
            enabled: enabled,
            load: loadInstructions,
            loadEntry: loadInstructionsEntry,
          ),
          if (supportsSystemPromptOverride &&
              (enabled || controller.instructions.text.trim().isNotEmpty)) ...[
            const SizedBox(height: FluttyTheme.spacingSm),
            SegmentedButton<AcpSystemPromptMode>(
              key: const ValueKey('acp-workspace-system-prompt-mode'),
              segments: const [
                ButtonSegment<AcpSystemPromptMode>(
                  value: AcpSystemPromptMode.append,
                  label: Text('Append'),
                ),
                ButtonSegment<AcpSystemPromptMode>(
                  value: AcpSystemPromptMode.override,
                  label: Text('Replace'),
                ),
              ],
              emptySelectionAllowed: !controller.hasEffectiveSystemPromptMode,
              selected: controller.hasEffectiveSystemPromptMode
                  ? <AcpSystemPromptMode>{controller.systemPromptMode}
                  : const <AcpSystemPromptMode>{},
              showSelectedIcon: false,
              onSelectionChanged: enabled
                  ? (selection) {
                      if (selection.isEmpty) return;
                      controller.setSystemPromptMode(selection.single);
                    }
                  : null,
            ),
            if (!controller.hasEffectiveSystemPromptMode) ...[
              const SizedBox(height: FluttyTheme.spacingXs),
              Text(
                'Uses any saved mode for this folder unless you choose Append '
                'or Replace.',
                key: const ValueKey(
                  'acp-workspace-system-prompt-inherited-note',
                ),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ] else if (controller.systemPromptMode ==
                AcpSystemPromptMode.override) ...[
              const SizedBox(height: FluttyTheme.spacingXs),
              Text(
                'Replaces the agent’s default system prompt for this session.',
                key: const ValueKey(
                  'acp-workspace-system-prompt-override-note',
                ),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: legibleColor(
                    theme.colorScheme.tertiary,
                    background: theme.colorScheme.surface,
                  ),
                ),
              ),
            ],
          ],
        ],
      );
    },
  );
}

class _InstructionsField extends StatefulWidget {
  const _InstructionsField({
    required this.controller,
    required this.enabled,
    required this.load,
    required this.loadEntry,
    super.key,
  });
  final AcpSessionWorkspaceController controller;
  final bool enabled;
  final Future<String?> Function()? load;
  final Future<AcpWorkspaceInstructions?> Function()? loadEntry;
  @override
  State<_InstructionsField> createState() => _InstructionsFieldState();
}

class _InstructionsFieldState extends State<_InstructionsField> {
  bool _loading = false;
  String? _error;
  Future<void> _read() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final controller = widget.controller;
    final generation = controller._instructionsRevision;
    try {
      final saved = widget.loadEntry != null
          ? await widget.loadEntry!()
          : switch (await widget.load?.call()) {
              final text? => AcpWorkspaceInstructions(text: text),
              null => null,
            };
      if (mounted && generation == controller._instructionsRevision) {
        if (saved == null) {
          controller.clearLoadedInstructions();
          setState(() => _error = 'No instructions saved for this folder.');
        } else {
          controller.applyLoadedInstructions(saved);
        }
      }
    } on Object {
      if (mounted && generation == controller._instructionsRevision) {
        setState(
          () => _error =
              'Could not load instructions. Check the host connection.',
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasLoader = widget.loadEntry != null || widget.load != null;
    return TextField(
      key: const ValueKey('acp-workspace-instructions'),
      controller: widget.controller.instructions,
      onChanged: (_) {
        widget.controller._markInstructionsEdited();
        setState(() => _error = null);
      },
      enabled: widget.enabled,
      minLines: 1,
      maxLines: 5,
      maxLength: kAcpWorkspaceInstructionsMaxLength,
      decoration: InputDecoration(
        hintText: 'Optional instructions for this host and folder',
        helperText: _error ?? 'Saved on this device for this host and folder.',
        helperMaxLines: 2,
        suffixIcon: IconButton(
          tooltip: 'Load saved instructions',
          icon: const Icon(Icons.description_outlined),
          onPressed:
              !widget.enabled ||
                  _loading ||
                  widget.controller._instructionsEdited ||
                  !hasLoader
              ? null
              : _read,
        ),
        counterText: '',
      ),
    );
  }
}

/// A quiet header action: the sheet's one teal signal stays on its primary
/// Start button, so these utility actions use the secondary ink.
class _SecondaryAction extends StatelessWidget {
  const _SecondaryAction({
    required this.icon,
    required this.label,
    required this.onPressed,
    super.key,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => TextButton.icon(
    onPressed: onPressed,
    style: TextButton.styleFrom(
      foregroundColor: Theme.of(context).colorScheme.onSurfaceVariant,
      // A 44px row keeps the touch target while letting the label sit close
      // to its controls, like the sheet's other section labels.
      minimumSize: const Size(44, 44),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: const EdgeInsets.symmetric(horizontal: 12),
    ),
    icon: Icon(icon, size: 18),
    label: Text(label),
  );
}

class _HeaderRow extends StatelessWidget {
  const _HeaderRow({required this.label, required this.action, this.detail});

  final String label;
  final String? detail;
  final Widget action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Text(label, style: theme.textTheme.labelLarge),
        if (detail != null) ...[
          const SizedBox(width: FluttyTheme.spacingSm),
          Text(
            detail!,
            style: FluttyTheme.monoStyle.copyWith(
              fontSize: 12,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
        const Spacer(),
        action,
      ],
    );
  }
}
