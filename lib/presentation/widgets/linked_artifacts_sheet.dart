import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/terminal_theme.dart' show legibleColor;
import '../../domain/models/window_linked_artifact.dart';
import 'linked_artifact_floating_bar.dart'
    show
        LinkedArtifactFileOpener,
        LinkedArtifactUrlLauncher,
        launchLinkedArtifactUrl;
import 'linked_artifact_icon.dart';
import 'terminal_overlay_focus.dart';

/// Callback that hides/removes an artifact from its chat window.
typedef LinkedArtifactMutationCallback = Future<bool> Function(
  WindowLinkedArtifact artifact,
);

/// Presents all linked artifacts for a chat or MonkeyMux window in a quiet,
/// flat modal bottom sheet with explicit destination hostnames, Copy URL, and
/// optional Hide/Undo.
Future<void> showLinkedArtifactsSheet({
  required BuildContext context,
  required List<WindowLinkedArtifact> artifacts,
  ValueListenable<List<WindowLinkedArtifact>>? artifactsListenable,
  LinkedArtifactUrlLauncher onOpenUrl = launchLinkedArtifactUrl,
  LinkedArtifactFileOpener? onOpenFile,
  LinkedArtifactMutationCallback? onRemove,
  LinkedArtifactMutationCallback? onRestore,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  requestFocus: terminalOverlayRouteRequestFocus(context),
  builder: (sheetContext) => LinkedArtifactsSheet(
    artifacts: artifacts,
    artifactsListenable: artifactsListenable,
    onOpenUrl: onOpenUrl,
    onOpenFile: onOpenFile == null
        ? null
        : (artifact) async {
            Navigator.of(sheetContext).pop();
            await onOpenFile(artifact);
          },
    onRemove: onRemove,
    onRestore: onRestore,
  ),
);

/// Modal bottom sheet body listing every durable artifact linked to a window.
class LinkedArtifactsSheet extends StatefulWidget {
  /// Creates a linked-artifacts sheet body.
  const LinkedArtifactsSheet({
    required this.artifacts,
    this.artifactsListenable,
    this.onOpenUrl = launchLinkedArtifactUrl,
    this.onOpenFile,
    this.onRemove,
    this.onRestore,
    super.key,
  });

  /// Initial list of artifacts when [artifactsListenable] is omitted.
  final List<WindowLinkedArtifact> artifacts;

  /// Optional live updates while the sheet remains open.
  final ValueListenable<List<WindowLinkedArtifact>>? artifactsListenable;

  /// Opens a validated artifact URL externally.
  final LinkedArtifactUrlLauncher onOpenUrl;

  /// Opens a remote-host `file` artifact inside MonkeySSH's SFTP viewer.
  final LinkedArtifactFileOpener? onOpenFile;

  /// Optional handler to hide an artifact from the current window.
  final LinkedArtifactMutationCallback? onRemove;

  /// Optional handler to undo hiding an artifact.
  final LinkedArtifactMutationCallback? onRestore;

  @override
  State<LinkedArtifactsSheet> createState() => _LinkedArtifactsSheetState();
}

class _LinkedArtifactsSheetState extends State<LinkedArtifactsSheet> {
  final Set<String> _optimisticallyRemoved = <String>{};
  String? _feedbackMessage;
  WindowLinkedArtifact? _undoArtifact;
  Timer? _feedbackTimer;

  @override
  void dispose() {
    _feedbackTimer?.cancel();
    super.dispose();
  }

  void _showFeedback(String message, {WindowLinkedArtifact? undoArtifact}) {
    _feedbackTimer?.cancel();
    if (!mounted) return;
    setState(() {
      _feedbackMessage = message;
      _undoArtifact = undoArtifact;
    });
    _feedbackTimer = Timer(Duration(seconds: undoArtifact == null ? 2 : 5), () {
      if (!mounted) return;
      setState(() {
        _feedbackMessage = null;
        _undoArtifact = null;
      });
    });
  }

  Future<void> _copyTarget(WindowLinkedArtifact artifact) async {
    final text = artifact.copyValue;
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    unawaited(HapticFeedback.selectionClick());
    _showFeedback(
      artifact.isLocalFile
          ? 'Copied path to clipboard'
          : 'Copied URL to clipboard',
    );
  }

  Future<void> _openArtifact(WindowLinkedArtifact artifact) async {
    if (artifact.isLocalFile) {
      final openFile = widget.onOpenFile;
      if (openFile == null) return;
      unawaited(HapticFeedback.selectionClick());
      await openFile(artifact);
      return;
    }
    final uri = artifact.parsedUri;
    if (uri == null) return;
    unawaited(HapticFeedback.selectionClick());
    await widget.onOpenUrl(uri);
  }

  Future<void> _hideArtifact(WindowLinkedArtifact artifact) async {
    final onRemove = widget.onRemove;
    if (onRemove == null) return;
    final key = artifact.canonicalKey;
    setState(() => _optimisticallyRemoved.add(key));
    bool removed;
    try {
      removed = await onRemove(artifact);
    } on Object {
      removed = false;
    }
    if (!mounted) return;
    if (!removed) {
      setState(() => _optimisticallyRemoved.remove(key));
      _showFeedback('Could not hide artifact');
      return;
    }
    _showFeedback(
      'Hidden from this chat',
      undoArtifact: widget.onRestore != null ? artifact : null,
    );
  }

  Future<void> _undoHide() async {
    final artifact = _undoArtifact;
    final onRestore = widget.onRestore;
    if (artifact == null || onRestore == null) return;
    final key = artifact.canonicalKey;
    _feedbackTimer?.cancel();
    bool restored;
    try {
      restored = await onRestore(artifact);
    } on Object {
      restored = false;
    }
    if (!mounted) return;
    if (!restored) {
      _showFeedback('Could not restore artifact', undoArtifact: artifact);
      return;
    }
    setState(() {
      _optimisticallyRemoved.remove(key);
      _feedbackMessage = null;
      _undoArtifact = null;
    });
  }

  Widget _buildBody(
    BuildContext context,
    List<WindowLinkedArtifact> sourceArtifacts,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final surface = theme.bottomSheetTheme.backgroundColor ?? scheme.surface;
    final muted = legibleColor(scheme.onSurfaceVariant, background: surface);
    final ordered = sortWindowLinkedArtifacts(
      sourceArtifacts.where(
        (a) => !_optimisticallyRemoved.contains(a.canonicalKey),
      ),
    );
    final minTouchTarget = switch (theme.platform) {
      TargetPlatform.iOS || TargetPlatform.macOS => 44.0,
      _ => kMinInteractiveDimension,
    };

    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.82,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(20, 0, 8, 8),
            child: Row(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          'linked artifacts',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: FluttyTheme.displayMono(
                            fontSize: 18,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                      if (ordered.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        Text(
                          '${ordered.length}',
                          style: FluttyTheme.monoStyle.copyWith(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: muted,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                IconButton(
                  key: const ValueKey('linked-artifacts-sheet-close'),
                  tooltip: 'Close linked artifacts',
                  icon: Icon(Icons.close, color: muted),
                  constraints: BoxConstraints.tightFor(
                    width: minTouchTarget,
                    height: minTouchTarget,
                  ),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),
          Divider(height: 1, thickness: 1, color: scheme.outlineVariant),
          if (ordered.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 24, 20, 24),
              child: Text(
                'No linked artifacts on this window.',
                style: theme.textTheme.bodyMedium?.copyWith(color: muted),
              ),
            )
          else
            Flexible(
              child: ListView.separated(
                key: const ValueKey('linked-artifacts-list'),
                shrinkWrap: true,
                itemCount: ordered.length,
                separatorBuilder: (_, _) => Divider(
                  height: 1,
                  thickness: 1,
                  indent: 20,
                  endIndent: 20,
                  color: scheme.outlineVariant,
                ),
                itemBuilder: (context, index) => _LinkedArtifactSheetRow(
                  artifact: ordered[index],
                  surface: surface,
                  minTouchTarget: minTouchTarget,
                  canOpen:
                      !ordered[index].isLocalFile || widget.onOpenFile != null,
                  onOpen: () => unawaited(_openArtifact(ordered[index])),
                  onCopyTarget: () => unawaited(_copyTarget(ordered[index])),
                  onHide: widget.onRemove == null
                      ? null
                      : () => unawaited(_hideArtifact(ordered[index])),
                ),
              ),
            ),
          if (_feedbackMessage case final message?) ...[
            Divider(height: 1, thickness: 1, color: scheme.outlineVariant),
            Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(20, 8, 12, 8),
              child: Semantics(
                liveRegion: true,
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        message,
                        key: const ValueKey('linked-artifacts-feedback'),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurface,
                        ),
                      ),
                    ),
                    if (_undoArtifact != null)
                      TextButton(
                        key: const ValueKey('linked-artifacts-undo'),
                        onPressed: () => unawaited(_undoHide()),
                        child: const Text('Undo'),
                      ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: FluttyTheme.spacingSm),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final listenable = widget.artifactsListenable;
    if (listenable == null) {
      return _buildBody(context, widget.artifacts);
    }
    return ValueListenableBuilder<List<WindowLinkedArtifact>>(
      valueListenable: listenable,
      builder: (context, liveArtifacts, _) =>
          _buildBody(context, liveArtifacts),
    );
  }
}

class _LinkedArtifactSheetRow extends StatelessWidget {
  const _LinkedArtifactSheetRow({
    required this.artifact,
    required this.surface,
    required this.minTouchTarget,
    required this.canOpen,
    required this.onOpen,
    required this.onCopyTarget,
    this.onHide,
  });

  final WindowLinkedArtifact artifact;
  final Color surface;
  final double minTouchTarget;
  final bool canOpen;
  final VoidCallback onOpen;
  final VoidCallback onCopyTarget;
  final VoidCallback? onHide;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = legibleColor(scheme.onSurfaceVariant, background: surface);
    final titleColor = legibleColor(scheme.onSurface, background: surface);
    final repoLabel = artifact.repo;
    final hasRepoAndNumber =
        !artifact.isLocalFile &&
        repoLabel != null &&
        repoLabel.isNotEmpty &&
        artifact.number != null &&
        artifact.number! > 0;
    final refPrefix = hasRepoAndNumber ? repoLabel : artifact.referenceLabel;
    final refSuffix = hasRepoAndNumber ? artifact.compactLabel : null;
    final statusLabel = artifact.statusLabel;
    final reportedAge = artifact.reportedAgeLabel();
    final destinationText = artifact.isLocalFile
        ? artifact.compactPathDisplay
        : artifact.hostDisplay;
    final destinationSemantic = artifact.isLocalFile
        ? (artifact.path ?? '')
        : artifact.hostDisplay;
    final destinationIcon = artifact.isLocalFile
        ? Icons.folder_open_outlined
        : Icons.open_in_new_rounded;
    final refSemantic = [
      if (artifact.referenceLabel case final fullRef? when fullRef.isNotEmpty)
        fullRef,
      if (statusLabel != null && statusLabel.isNotEmpty) statusLabel,
    ].join(', ');

    return Row(
      children: [
        Expanded(
          child: Semantics(
            button: canOpen,
            label:
                '${artifact.displayTitle}'
                '${refSemantic.isNotEmpty ? ', $refSemantic' : ''}'
                '${destinationSemantic.isNotEmpty ? ', $destinationSemantic' : ''}',
            hint: artifact.isLocalFile
                ? (canOpen ? 'Double tap to open in file viewer' : null)
                : 'Double tap to open in browser',
            child: InkWell(
              key: ValueKey('linked-artifact-row-${artifact.canonicalKey}'),
              onTap: canOpen ? onOpen : null,
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(20, 10, 4, 10),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: LinkedArtifactIcon(
                        artifact: artifact,
                        size: 18,
                        color: muted,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            artifact.displayTitle,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w600,
                              height: 1.28,
                              color: titleColor,
                            ),
                          ),
                          if ((refPrefix != null && refPrefix.isNotEmpty) ||
                              refSuffix != null ||
                              (statusLabel != null &&
                                  statusLabel.isNotEmpty)) ...[
                            const SizedBox(height: 3),
                            Wrap(
                              crossAxisAlignment: WrapCrossAlignment.center,
                              runSpacing: 2,
                              children: [
                                if (refPrefix != null && refPrefix.isNotEmpty)
                                  Text(
                                    refPrefix,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: FluttyTheme.monoStyle.copyWith(
                                      fontSize: 12,
                                      height: 1.3,
                                      color: muted,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                if (refSuffix != null)
                                  Text(
                                    refSuffix,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: FluttyTheme.monoStyle.copyWith(
                                      fontSize: 12,
                                      height: 1.3,
                                      color: muted,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                if (statusLabel != null &&
                                    statusLabel.isNotEmpty)
                                  Text(
                                    (refPrefix != null &&
                                                refPrefix.isNotEmpty) ||
                                            refSuffix != null
                                        ? ' · $statusLabel'
                                        : statusLabel,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: FluttyTheme.monoStyle.copyWith(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      height: 1.3,
                                      color: titleColor,
                                    ),
                                  ),
                              ],
                            ),
                          ],
                          if (destinationText.isNotEmpty ||
                              reportedAge != null) ...[
                            const SizedBox(height: 2),
                            Wrap(
                              crossAxisAlignment: WrapCrossAlignment.center,
                              runSpacing: 2,
                              children: [
                                if (destinationText.isNotEmpty)
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Flexible(
                                        child: Text(
                                          destinationText,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: FluttyTheme.monoStyle.copyWith(
                                            fontSize: 11.5,
                                            height: 1.3,
                                            color: muted,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 3),
                                      Icon(
                                        destinationIcon,
                                        size: 11.5,
                                        color: muted,
                                      ),
                                    ],
                                  ),
                                if (reportedAge != null)
                                  Text(
                                    destinationText.isNotEmpty
                                        ? ' · $reportedAge'
                                        : 'reported $reportedAge',
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: FluttyTheme.monoStyle.copyWith(
                                      fontSize: 11.5,
                                      height: 1.3,
                                      color: muted,
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        IconButton(
          key: ValueKey('linked-artifact-copy-${artifact.canonicalKey}'),
          tooltip: artifact.isLocalFile ? 'Copy path' : 'Copy URL',
          icon: Icon(Icons.copy_rounded, size: 18, color: muted),
          constraints: BoxConstraints.tightFor(
            width: minTouchTarget,
            height: minTouchTarget,
          ),
          onPressed: onCopyTarget,
        ),
        if (onHide != null)
          IconButton(
            key: ValueKey('linked-artifact-hide-${artifact.canonicalKey}'),
            tooltip: 'Hide from this chat',
            icon: Icon(Icons.visibility_off_outlined, size: 18, color: muted),
            constraints: BoxConstraints.tightFor(
              width: minTouchTarget,
              height: minTouchTarget,
            ),
            onPressed: onHide,
          ),
        const SizedBox(width: 4),
      ],
    );
  }
}
