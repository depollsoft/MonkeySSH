import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widget_previews.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import 'remote_markdown_targets.dart';
import 'sftp_browser_logic.dart';
import 'sftp_browser_view.dart';

/// Action chosen from the SFTP browser's bottom "add to folder" sheet.
enum SftpAddAction {
  /// Create a new remote text file and open it in the editor.
  newFile,

  /// Create a new remote directory.
  newFolder,

  /// Upload one or more local files into the current directory.
  uploadFiles,
}

/// Outcome of the "new file" prompt sheet.
sealed class SftpCreateFileResult {
  const SftpCreateFileResult();
}

/// The user confirmed [fileName] for a new remote text file.
final class SftpCreateFileConfirmed extends SftpCreateFileResult {
  /// Creates a confirmed result for [fileName].
  const SftpCreateFileConfirmed(this.fileName);

  /// Validated, trimmed file name.
  final String fileName;
}

/// The user chose to open an existing file with the typed name instead.
final class SftpCreateFileOpenExisting extends SftpCreateFileResult {
  /// Creates an open-existing result for [file].
  const SftpCreateFileOpenExisting(this.file);

  /// The existing directory entry in the current folder.
  final SftpName file;
}

/// Shows the thumb-reachable sheet for adding files or folders to
/// [directoryPath].
Future<SftpAddAction?> showSftpAddActionSheet(
  BuildContext context, {
  required String directoryPath,
}) => showModalBottomSheet<SftpAddAction>(
  context: context,
  showDragHandle: true,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (context) => _SftpAddActionSheet(directoryPath: directoryPath),
);

/// Shows the keyboard-aware sheet for naming a new remote text file in
/// [directoryPath].
///
/// [existingEntries] enables instant collision detection and lets the user
/// jump straight into an existing file if they typed its name. [onVerify],
/// when provided, runs asynchronously on submit before closing the sheet and
/// returns an inline error message to block creation, or `null` to proceed.
Future<SftpCreateFileResult?> showSftpCreateFileSheet(
  BuildContext context, {
  required String directoryPath,
  required List<SftpName> existingEntries,
  required bool showHidden,
  Future<String?> Function(String fileName)? onVerify,
}) => showModalBottomSheet<SftpCreateFileResult>(
  context: context,
  showDragHandle: true,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (context) => _SftpCreateFileSheet(
    directoryPath: directoryPath,
    existingEntries: existingEntries,
    showHidden: showHidden,
    onVerify: onVerify,
  ),
);

Color _sheetMutedTextColor(ThemeData theme) =>
    theme.textTheme.bodyMedium?.color ?? theme.colorScheme.onSurfaceVariant;

Color _sheetInputSurfaceColor(ThemeData theme) =>
    theme.inputDecorationTheme.fillColor ??
    theme.colorScheme.surfaceContainerHighest;

String _directoryPrefixDisplay(String directoryPath) =>
    directoryPath.endsWith('/') ? directoryPath : '$directoryPath/';

class _SftpAddActionSheet extends StatelessWidget {
  const _SftpAddActionSheet({required this.directoryPath});

  final String directoryPath;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = _sheetMutedTextColor(theme);

    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 8, 10),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'add to folder',
                          style: FluttyTheme.displayMono(
                            fontSize: 15,
                            color: scheme.onSurface,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Row(
                          children: [
                            Icon(Icons.folder_outlined, size: 13, color: muted),
                            const SizedBox(width: 5),
                            Expanded(
                              child: Text(
                                directoryPath,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: FluttyTheme.monoStyle.copyWith(
                                  fontSize: 12,
                                  color: muted,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Close',
                    onPressed: () => Navigator.of(context).pop(),
                    constraints: const BoxConstraints.tightFor(
                      width: 44,
                      height: 44,
                    ),
                    padding: EdgeInsets.zero,
                    icon: Icon(Icons.close, size: 20, color: muted),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            const SizedBox(height: 6),
            _AddActionRow(
              icon: Icons.note_add_outlined,
              title: 'New file',
              subtitle: 'Create a text file and open in editor',
              emphasizeIcon: true,
              onTap: () => Navigator.of(context).pop(SftpAddAction.newFile),
            ),
            _AddActionRow(
              icon: Icons.create_new_folder_outlined,
              title: 'New folder',
              subtitle: 'Create a directory here',
              onTap: () => Navigator.of(context).pop(SftpAddAction.newFolder),
            ),
            _AddActionRow(
              icon: Icons.upload_file_outlined,
              title: 'Upload files',
              subtitle: 'Choose files from this device',
              onTap: () => Navigator.of(context).pop(SftpAddAction.uploadFiles),
            ),
            const SizedBox(height: 10),
          ],
        ),
      ),
    );
  }
}

class _AddActionRow extends StatelessWidget {
  const _AddActionRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.emphasizeIcon = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool emphasizeIcon;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = _sheetMutedTextColor(theme);
    final accent = resolveSftpTintedAccentColors(
      theme,
      baseSurface: scheme.surface,
      darkAlpha: 0.26,
    );
    final wellBg = emphasizeIcon
        ? accent.background
        : _sheetInputSurfaceColor(theme);
    final wellBorder = emphasizeIcon
        ? scheme.primary.withValues(alpha: 0.55)
        : scheme.outlineVariant;
    final iconColor = emphasizeIcon ? accent.foreground : scheme.onSurface;

    return InkWell(
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 60),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: wellBg,
                  borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
                  border: Border.all(color: wellBorder),
                ),
                alignment: Alignment.center,
                child: Icon(icon, size: 20, color: iconColor),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: scheme.onSurface,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: theme.textTheme.bodySmall?.copyWith(color: muted),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right,
                size: 18,
                color: muted.withValues(alpha: 0.8),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SftpCreateFileSheet extends StatefulWidget {
  const _SftpCreateFileSheet({
    required this.directoryPath,
    required this.existingEntries,
    required this.showHidden,
    this.onVerify,
  });

  final String directoryPath;
  final List<SftpName> existingEntries;
  final bool showHidden;
  final Future<String?> Function(String fileName)? onVerify;

  @override
  State<_SftpCreateFileSheet> createState() => _SftpCreateFileSheetState();
}

class _SftpCreateFileSheetState extends State<_SftpCreateFileSheet> {
  final TextEditingController _controller = TextEditingController();
  final FocusNode _focusNode = FocusNode(debugLabel: 'sftp-new-file-field');
  bool _verifying = false;
  String? _verifyError;
  late final Map<String, SftpName> _entriesByName = {
    for (final entry in widget.existingEntries) entry.filename: entry,
  };

  @override
  void dispose() {
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  SftpName? _matchingEntry(String trimmedName) =>
      trimmedName.isEmpty ? null : _entriesByName[trimmedName];

  void _applyPreset(String preset) {
    if (_verifying) {
      return;
    }
    unawaited(HapticFeedback.selectionClick());
    final next = applySftpFileExtensionPreset(_controller.value, preset);
    setState(() {
      _verifyError = null;
      _controller.value = next;
    });
    _focusNode.requestFocus();
  }

  Future<void> _submit() async {
    if (_verifying) {
      return;
    }
    final trimmed = _controller.text.trim();
    if (validateSftpNewFileName(trimmed) != null) {
      return;
    }
    if (_matchingEntry(trimmed) != null) {
      return;
    }
    final route = ModalRoute.of(context);
    final verify = widget.onVerify;
    if (verify != null) {
      setState(() {
        _verifying = true;
        _verifyError = null;
      });
      final error = await verify(trimmed);
      if (!mounted || !(route?.isCurrent ?? false)) {
        return;
      }
      if (error != null) {
        setState(() {
          _verifying = false;
          _verifyError = error;
        });
        return;
      }
    }
    if (!mounted || !(route?.isCurrent ?? false)) {
      return;
    }
    Navigator.of(context).pop(SftpCreateFileConfirmed(trimmed));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = _sheetMutedTextColor(theme);
    final inputFill = _sheetInputSurfaceColor(theme);
    final viewInsetsBottom = MediaQuery.viewInsetsOf(context).bottom;
    final directoryPrefix = _directoryPrefixDisplay(widget.directoryPath);

    return Padding(
      padding: EdgeInsets.only(bottom: viewInsetsBottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          child: ValueListenableBuilder<TextEditingValue>(
            valueListenable: _controller,
            builder: (context, value, _) {
              final raw = value.text;
              final trimmed = raw.trim();
              final formatError = raw.isEmpty
                  ? null
                  : validateSftpNewFileName(raw);
              final existing = formatError == null
                  ? _matchingEntry(trimmed)
                  : null;
              final existingError = existing == null
                  ? null
                  : existing.attr.isDirectory
                  ? 'A folder named "$trimmed" already exists here.'
                  : 'A file named "$trimmed" already exists here.';
              final activeError = formatError ?? existingError ?? _verifyError;
              final canSubmit =
                  !_verifying &&
                  trimmed.isNotEmpty &&
                  validateSftpNewFileName(trimmed) == null &&
                  existing == null;
              final canOpenExisting =
                  !_verifying && existing != null && !existing.attr.isDirectory;
              final hiddenNotice =
                  activeError == null &&
                  trimmed.isNotEmpty &&
                  !widget.showHidden &&
                  isHiddenSftpName(trimmed);
              final capability = activeError == null && trimmed.isNotEmpty
                  ? describeSftpEditorCapabilities(trimmed)
                  : null;
              final previewIcon = trimmed.isEmpty
                  ? Icons.note_add_outlined
                  : resolveSftpFileIcon(isDirectory: false, filename: trimmed);
              final prefixColor = activeError != null
                  ? scheme.error
                  : trimmed.isNotEmpty
                  ? scheme.primary
                  : muted;

              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 8, 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'new file',
                                style: FluttyTheme.displayMono(
                                  fontSize: 15,
                                  color: scheme.onSurface,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Row(
                                children: [
                                  Icon(
                                    Icons.folder_outlined,
                                    size: 13,
                                    color: muted,
                                  ),
                                  const SizedBox(width: 5),
                                  Expanded(
                                    child: Text(
                                      directoryPrefix,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: FluttyTheme.monoStyle.copyWith(
                                        fontSize: 12,
                                        color: muted,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          tooltip: 'Close',
                          onPressed: _verifying
                              ? null
                              : () => Navigator.of(context).pop(),
                          constraints: const BoxConstraints.tightFor(
                            width: 44,
                            height: 44,
                          ),
                          padding: EdgeInsets.zero,
                          icon: Icon(Icons.close, size: 20, color: muted),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: Semantics(
                      label: 'New file name',
                      child: TextField(
                        key: const ValueKey('sftpNewFileNameField'),
                        controller: _controller,
                        focusNode: _focusNode,
                        autofocus: true,
                        enabled: !_verifying,
                        autocorrect: false,
                        enableSuggestions: false,
                        textInputAction: TextInputAction.done,
                        style: FluttyTheme.monoStyle.copyWith(
                          fontSize: 15,
                          color: scheme.onSurface,
                        ),
                        onChanged: (_) {
                          if (_verifyError != null) {
                            setState(() => _verifyError = null);
                          }
                        },
                        onSubmitted: (_) {
                          if (canSubmit) {
                            unawaited(_submit());
                          }
                        },
                        decoration: InputDecoration(
                          filled: true,
                          fillColor: inputFill,
                          hintText: 'notes.md or .env',
                          hintStyle: FluttyTheme.monoStyle.copyWith(
                            fontSize: 14,
                            color: muted,
                          ),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 14,
                          ),
                          prefixIcon: Icon(
                            previewIcon,
                            size: 20,
                            color: prefixColor,
                          ),
                          suffixIcon: _verifying
                              ? const Padding(
                                  padding: EdgeInsets.all(14),
                                  child: SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  ),
                                )
                              : raw.isNotEmpty
                              ? IconButton(
                                  tooltip: 'Clear file name',
                                  onPressed: () {
                                    setState(() {
                                      _verifyError = null;
                                      _controller.clear();
                                    });
                                    _focusNode.requestFocus();
                                  },
                                  constraints: const BoxConstraints.tightFor(
                                    width: 44,
                                    height: 44,
                                  ),
                                  padding: EdgeInsets.zero,
                                  icon: Icon(
                                    Icons.close,
                                    size: 18,
                                    color: muted,
                                  ),
                                )
                              : null,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(
                              FluttyTheme.radiusMd,
                            ),
                            borderSide: BorderSide(
                              color: activeError != null
                                  ? scheme.error
                                  : scheme.outline,
                            ),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(
                              FluttyTheme.radiusMd,
                            ),
                            borderSide: BorderSide(
                              color: activeError != null
                                  ? scheme.error
                                  : scheme.outline,
                            ),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(
                              FluttyTheme.radiusMd,
                            ),
                            borderSide: BorderSide(
                              color: activeError != null
                                  ? scheme.error
                                  : scheme.primary,
                              width: 2,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
                    child: _CreateFileFeedbackRow(
                      error: activeError,
                      hiddenNotice: hiddenNotice,
                      capability: capability,
                      isMarkdown:
                          trimmed.isNotEmpty && isMarkdownFileName(trimmed),
                      hasName: trimmed.isNotEmpty,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Row(
                        children: [
                          for (
                            var i = 0;
                            i < sftpNewFileExtensionPresets.length;
                            i++
                          ) ...[
                            if (i > 0) const SizedBox(width: 6),
                            _ExtensionPresetChip(
                              preset: sftpNewFileExtensionPresets[i],
                              selected: _isPresetSelected(
                                trimmed,
                                sftpNewFileExtensionPresets[i],
                              ),
                              enabled: !_verifying,
                              onTap: () =>
                                  _applyPreset(sftpNewFileExtensionPresets[i]),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        TextButton(
                          onPressed: _verifying
                              ? null
                              : () => Navigator.of(context).pop(),
                          child: const Text('Cancel'),
                        ),
                        if (canOpenExisting)
                          FilledButton.tonalIcon(
                            onPressed: () =>
                                Navigator.of(context)
                                    .pop(SftpCreateFileOpenExisting(existing)),
                            icon: const Icon(Icons.open_in_new, size: 18),
                            label: const Text('Open existing'),
                          )
                        else
                          FilledButton.icon(
                            onPressed: canSubmit
                                ? () => unawaited(_submit())
                                : null,
                            icon: const Icon(Icons.edit_outlined, size: 18),
                            label: Text(
                              _verifying ? 'Checking…' : 'Create & edit',
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  bool _isPresetSelected(String trimmedName, String preset) {
    if (trimmedName.isEmpty) {
      return false;
    }
    final lower = trimmedName.toLowerCase();
    if (preset == '.env') {
      return lower == '.env';
    }
    return lower.endsWith(preset);
  }
}

class _CreateFileFeedbackRow extends StatelessWidget {
  const _CreateFileFeedbackRow({
    required this.error,
    required this.hiddenNotice,
    required this.capability,
    required this.isMarkdown,
    required this.hasName,
  });

  final String? error;
  final bool hiddenNotice;
  final String? capability;
  final bool isMarkdown;
  final bool hasName;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = _sheetMutedTextColor(theme);

    final IconData icon;
    final String text;
    final Color color;
    final bool isError;

    if (error != null) {
      icon = Icons.error_outline;
      text = error!;
      color = scheme.error;
      isError = true;
    } else if (hiddenNotice) {
      icon = Icons.visibility_off_outlined;
      text = 'Hidden files are off — stays highlighted after saving.';
      color = muted;
      isError = false;
    } else if (capability != null) {
      icon = isMarkdown ? Icons.article_outlined : Icons.code;
      text = capability!;
      color = muted;
      isError = false;
    } else if (hasName) {
      icon = Icons.notes_outlined;
      text = 'Plain text · opens in editor';
      color = muted;
      isError = false;
    } else {
      icon = Icons.edit_outlined;
      text = 'Opens in the editor; written to the host when you save.';
      color = muted;
      isError = false;
    }

    return Semantics(
      liveRegion: isError,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 15, color: color),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodySmall?.copyWith(
                color: color,
                fontWeight: isError ? FontWeight.w500 : FontWeight.w400,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ExtensionPresetChip extends StatelessWidget {
  const _ExtensionPresetChip({
    required this.preset,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final String preset;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final accent = resolveSftpTintedAccentColors(
      theme,
      baseSurface: scheme.surface,
      darkAlpha: 0.30,
    );
    final bgColor = selected
        ? accent.background
        : _sheetInputSurfaceColor(theme);
    final borderColor = selected ? scheme.primary : scheme.outline;
    final foreground = selected ? accent.foreground : scheme.onSurface;

    return Semantics(
      button: true,
      selected: selected,
      enabled: enabled,
      label: 'Use extension $preset',
      child: Material(
        color: bgColor,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
          side: BorderSide(color: borderColor, width: selected ? 1.5 : 1),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(FluttyTheme.radiusSm),
          onTap: enabled ? onTap : null,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
              child: Center(
                child: ExcludeSemantics(
                  child: Text(
                    preset,
                    style: FluttyTheme.monoStyle.copyWith(
                      fontSize: 12.5,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                      color: enabled
                          ? foreground
                          : foreground.withValues(alpha: 0.5),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Interactive preview of the SFTP new-file sheet.
@Preview(name: 'SFTP new file sheet', size: Size(390, 360))
Widget sftpCreateFileSheetPreview() => MaterialApp(
  theme: FluttyTheme.dark,
  home: Scaffold(
    body: Align(
      alignment: Alignment.bottomCenter,
      child: Material(
        color: FluttyTheme.dark.colorScheme.surface,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(FluttyTheme.radiusLg),
        ),
        child: const _SftpCreateFileSheet(
          directoryPath: '/home/demo/project',
          existingEntries: [],
          showHidden: true,
        ),
      ),
    ),
  ),
);
