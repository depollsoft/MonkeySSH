import 'package:material_ui/material_ui.dart';

import '../../../domain/services/remote_file_service.dart';
import '../../widgets/terminal_overlay_focus.dart';

/// Directory under a project or user home that stores MonkeyMux instructions.
const monkeyMuxCustomInstructionsDirName = '.agents';

/// Markdown file name read by MonkeyMux for custom agent instructions.
const monkeyMuxCustomInstructionsFileName = 'monkeymux.md';

/// Relative path to MonkeyMux custom instructions from a workspace or home dir.
const monkeyMuxCustomInstructionsRelativePath =
    '$monkeyMuxCustomInstructionsDirName/$monkeyMuxCustomInstructionsFileName';

/// Home-relative path to user-level MonkeyMux custom instructions.
const monkeyMuxUserCustomInstructionsPath =
    '~/$monkeyMuxCustomInstructionsRelativePath';

/// Scope for editing MonkeyMux custom instructions.
enum MonkeyMuxCustomInstructionsScope {
  /// Instructions scoped to the connection's current project directory.
  project,

  /// Instructions scoped to the remote user's home directory.
  user,
}

/// Resolves the remote project custom instructions path for [projectDirectory].
///
/// Returns `null` when no usable working directory is available.
String? resolveProjectCustomInstructionsPath(String? projectDirectory) {
  final trimmed = projectDirectory?.trim();
  if (trimmed == null || trimmed.isEmpty) {
    return null;
  }
  if (trimmed == '~') {
    return monkeyMuxUserCustomInstructionsPath;
  }
  if (trimmed.startsWith('~/')) {
    final suffix = trimmed.substring(2).replaceAll(RegExp(r'/+$'), '');
    if (suffix.isEmpty) {
      return monkeyMuxUserCustomInstructionsPath;
    }
    return '~/$suffix/$monkeyMuxCustomInstructionsRelativePath';
  }
  final normalized = normalizeSftpAbsolutePath(trimmed);
  if (normalized == null) {
    return null;
  }
  return joinRemotePath(normalized, monkeyMuxCustomInstructionsRelativePath);
}

/// Prompts the user to pick whether to edit project-level or user-level
/// MonkeyMux custom instructions.
Future<MonkeyMuxCustomInstructionsScope?>
showMonkeyMuxCustomInstructionsScopeDialog({
  required BuildContext context,
  required String? projectDirectory,
}) {
  final projectPath = resolveProjectCustomInstructionsPath(projectDirectory);
  return showDialog<MonkeyMuxCustomInstructionsScope>(
    context: context,
    requestFocus: terminalOverlayRouteRequestFocus(context),
    builder: (dialogContext) {
      final theme = Theme.of(dialogContext);
      final mutedStyle = theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      );
      return AlertDialog(
        title: const Text('Custom instructions'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Choose which MonkeyMux instructions file to open in the '
                'SFTP editor.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
              ListTile(
                key: const ValueKey('custom-instructions-scope-project'),
                contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                leading: const Icon(Icons.folder_outlined),
                title: const Text('Project'),
                subtitle: Text(
                  projectPath ?? 'Current folder unavailable',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: mutedStyle,
                ),
                enabled: projectPath != null,
                onTap: projectPath == null
                    ? null
                    : () =>
                          Navigator.of(dialogContext)
                              .pop(MonkeyMuxCustomInstructionsScope.project),
              ),
              const SizedBox(height: 4),
              ListTile(
                key: const ValueKey('custom-instructions-scope-user'),
                contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                leading: const Icon(Icons.person_outline_rounded),
                title: const Text('User'),
                subtitle: Text(
                  monkeyMuxUserCustomInstructionsPath,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: mutedStyle,
                ),
                onTap: () =>
                    Navigator.of(dialogContext)
                        .pop(MonkeyMuxCustomInstructionsScope.user),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
        ],
      );
    },
  );
}
