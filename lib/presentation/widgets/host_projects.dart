import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/host_project.dart';
import '../../domain/models/monetization.dart';
import '../../domain/models/remote_multiplexer.dart';
import '../../domain/models/terminal_themes.dart';
import '../../domain/services/terminal_theme_service.dart';
import 'premium_access.dart';
import 'premium_badge.dart';
import 'terminal_theme_picker.dart';
import 'theme_preview_card.dart';

/// One project in the host list or the host editor.
class HostProjectTile extends StatelessWidget {
  /// Creates a row for [project].
  const HostProjectTile({
    required this.project,
    required this.onTap,
    this.onShowMenu,
    this.editing = false,
    this.active = false,
    super.key,
  });

  /// Project to display.
  final HostProject project;

  /// Opens the workspace or its editor.
  final VoidCallback onTap;

  /// Shows actions for this project at a global screen position.
  final ValueChanged<Offset>? onShowMenu;

  /// Show the edit affordance in host settings.
  final bool editing;

  /// Whether an attached terminal can be resumed.
  final bool active;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final accent = colors.onPrimaryContainer;
    final showMenu = onShowMenu;
    return InkWell(
      onTap: onTap,
      onLongPress: showMenu == null
          ? null
          : () {
              final box = context.findRenderObject()! as RenderBox;
              showMenu(box.localToGlobal(box.size.bottomLeft(Offset.zero)));
            },
      onSecondaryTapUp: showMenu == null
          ? null
          : (details) => showMenu(details.globalPosition),
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 9),
        child: Row(
          children: [
            Icon(
              active ? Icons.folder_open_rounded : Icons.folder_outlined,
              color: active ? accent : colors.onSurfaceVariant,
              size: 20,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    project.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: FluttyTheme.itemTitle(theme, fontSize: 14),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    project.directory.isEmpty ? '~' : project.directory,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: FluttyTheme.monoStyle.copyWith(
                      fontSize: 12,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (active)
              Text(
                'Resume',
                style: theme.textTheme.labelMedium?.copyWith(color: accent),
              ),
            Icon(
              editing ? Icons.edit_outlined : Icons.chevron_right_rounded,
              size: editing ? 18 : 20,
              color: active ? accent : colors.onSurfaceVariant,
            ),
          ],
        ),
      ),
    );
  }
}

/// A cancelled sheet returns null. A removed project returns a null entry.
Future<({HostProject? project})?> showHostProjectEditor(
  BuildContext context, {
  required Iterable<String> taken,
  required RemoteMuxBackend? backend,
  HostProject? project,
  String? folder,
}) => showModalBottomSheet<({HostProject? project})>(
  context: context,
  useSafeArea: true,
  isScrollControlled: true,
  builder: (_) => _HostProjectEditor(
    taken: taken,
    backend: backend,
    project: project,
    folder: folder,
  ),
);

/// Edits the extra projects in the current host draft.
class _HostProjectEditor extends StatefulWidget {
  /// Creates a project editor. A null [project] adds a new workspace.
  const _HostProjectEditor({
    required this.taken,
    required this.backend,
    this.project,
    this.folder,
  });

  /// The folder selected in the remote file browser.
  final String? folder;

  /// Other workspace names already used on this host.
  final Iterable<String> taken;

  /// The selected multiplexer, or null for a fresh login shell.
  final RemoteMuxBackend? backend;

  /// Project to change, when editing.
  final HostProject? project;

  @override
  State<_HostProjectEditor> createState() => _HostProjectEditorState();
}

class _HostProjectEditorState extends State<_HostProjectEditor> {
  final _formKey = GlobalKey<FormState>();
  late final _name = TextEditingController(
    text: widget.project?.name ?? _suggestName(widget.folder ?? ''),
  );
  late final _directory = TextEditingController(
    text: widget.project?.directory ?? widget.folder,
  );
  late bool _suggest = widget.project == null;
  late ProjectThemes _themes = widget.project?.themes ?? inheritHostThemes;

  @override
  void dispose() {
    _name.dispose();
    _directory.dispose();
    super.dispose();
  }

  String _suggestName(String value) {
    final parts = value
        .trim()
        .split(RegExp(r'[/\\]'))
        .where((part) => part.isNotEmpty);
    return parts.isEmpty
        ? ''
        : suggestMuxSessionName(
            label: parts.last,
            hostname: '',
            taken: widget.taken,
          );
  }

  void _save() {
    if (!_formKey.currentState!.validate()) return;
    Navigator.pop(context, (
      project: HostProject(
        name: _name.text.trim(),
        directory: _directory.text.trim(),
        themes: _themes,
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final editing = widget.project != null;
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          20,
          20,
          20,
          20 + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                editing ? 'Edit project' : 'Add project',
                style: theme.textTheme.titleLarge,
              ),
              const SizedBox(height: 20),
              TextFormField(
                key: const Key('project-directory'),
                controller: _directory,
                autofocus: !editing && widget.folder == null,
                readOnly: widget.folder != null,
                autocorrect: false,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  labelText: 'Project directory',
                  hintText: '~/src/app',
                  prefixIcon: Icon(Icons.folder_outlined),
                ),
                onChanged: (value) {
                  if (_suggest) _name.text = _suggestName(value);
                },
                validator: (value) => validateProjectDirectory(value!.trim()),
              ),
              const SizedBox(height: 16),
              TextFormField(
                key: const Key('project-workspace'),
                controller: _name,
                autocorrect: false,
                onChanged: (_) => _suggest = false,
                onFieldSubmitted: (_) => _save(),
                validator: (value) => validateProjectName(
                  value!.trim(),
                  widget.taken,
                  backend: widget.backend,
                ),
                decoration: InputDecoration(
                  labelText: switch (widget.backend) {
                    RemoteMuxBackend.monkeyMux => 'MonkeyMux workspace name',
                    RemoteMuxBackend.tmux => 'tmux session name',
                    _ => 'Project name',
                  },
                  prefixIcon: Icon(
                    widget.backend == null
                        ? Icons.terminal
                        : Icons.view_carousel_outlined,
                  ),
                  helperText: switch (widget.backend) {
                    RemoteMuxBackend.monkeyMux =>
                      'An existing workspace resumes where you left off.',
                    RemoteMuxBackend.tmux =>
                      'An existing tmux session resumes where you left off.',
                    _ => 'Reconnecting starts a new shell in this directory.',
                  },
                  helperMaxLines: 3,
                ),
              ),
              const SizedBox(height: 12),
              ProjectThemeFields(
                label: 'Project theme',
                themes: _themes,
                onChanged: (value) => setState(() => _themes = value),
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: _save,
                child: Text(editing ? 'Done' : 'Add project'),
              ),
              if (editing)
                TextButton(
                  onPressed: () => Navigator.pop(context, (project: null)),
                  child: Text(
                    'Remove project',
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Optional per-project overrides. Each appearance can follow the host.
class ProjectThemeFields extends ConsumerWidget {
  /// Creates theme fields for a primary workspace or a project editor.
  const ProjectThemeFields({
    required this.label,
    required this.themes,
    required this.onChanged,
    super.key,
  });

  /// Which project these overrides affect.
  final String label;

  /// Saved overrides in the current draft.
  final ProjectThemes themes;

  /// Updates the draft without changing the host defaults.
  final ValueChanged<ProjectThemes> onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final available = themes == inheritHostThemes
        ? TerminalThemes.all
        : ref.watch(allTerminalThemesProvider).asData?.value ??
              TerminalThemes.all;
    final names = [
      for (final id in [themes.light, themes.dark])
        if (id != null)
          TerminalThemes.getById(id, additionalThemes: available)?.name ??
              'Unavailable',
    ];
    Widget field({required bool dark}) {
      final selected = dark ? themes.dark : themes.light;
      void update(String? id) => onChanged(
        dark ? (light: themes.light, dark: id) : (light: id, dark: themes.dark),
      );
      return ThemeSelectionTile(
        label: dark ? 'Dark theme' : 'Light theme',
        defaultLabel: 'Use host theme',
        themeId: selected,
        themes: available,
        onClear: () => update(null),
        onTap: () async {
          final allowed = await requireMonetizationFeatureAccess(
            context: context,
            ref: ref,
            feature: MonetizationFeature.hostSpecificThemes,
            blockedAction: 'Save this project’s theme',
            blockedOutcome:
                'Unlock Pro to choose a terminal theme for this project.',
          );
          if (!allowed || !context.mounted) return;
          final theme = await showThemePickerDialog(
            context: context,
            currentThemeId: selected,
          );
          if (theme != null && context.mounted) update(theme.id);
        },
      );
    }

    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      shape: const Border(),
      collapsedShape: const Border(),
      leading: const Icon(Icons.palette_outlined),
      title: Row(
        children: [
          Flexible(child: Text(label)),
          const SizedBox(width: 8),
          const PremiumBadge(),
        ],
      ),
      subtitle: Text(
        names.isEmpty ? 'Use host theme' : names.join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      onExpansionChanged: (open) {
        if (open) FocusScope.of(context).unfocus();
      },
      children: [field(dark: false), field(dark: true)],
    );
  }
}
