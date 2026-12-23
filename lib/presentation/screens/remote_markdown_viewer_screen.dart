import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;

import '../../app/theme.dart';
import '../../domain/services/diagnostics_log_service.dart';
import '../../domain/services/remote_file_service.dart';
import '../widgets/acp_markdown.dart';
import '../widgets/cursor_block.dart';
import '../widgets/markdown_document_syntax.dart';
import '../widgets/markdown_document_view.dart';
import '../widgets/system_vertical_bar.dart';
import 'remote_markdown_targets.dart';

/// What a rendered remote document asks the SFTP browser to do.
@immutable
class RemoteMarkdownDocumentActions {
  /// Creates document actions.
  const RemoteMarkdownDocumentActions({
    required this.loadImage,
    required this.openRemotePath,
    this.openImage,
    this.describeDirectory,
  });

  /// Loads an image the document references.
  final MarkdownDocumentImageLoader loadImage;

  /// Follows a link from the document at `documentPath` to another file or
  /// folder on the host: a Markdown file opens rendered, a folder opens in
  /// the browser, other files open the way a tap in the browser opens them.
  final Future<void> Function(
    MarkdownRemotePathTarget target, {
    required String documentPath,
  })
  openRemotePath;

  /// Shows a tapped image full screen.
  final void Function(BuildContext context, MarkdownDocumentOpenedImage image)?
  openImage;

  /// Formats a folder for the running head, such as `~/project/docs`.
  final String Function(String directory)? describeDirectory;
}

/// Builds the rendered document body that the viewer and the editor's
/// preview share.
class RemoteMarkdownDocumentBody extends StatelessWidget {
  /// Creates a document body.
  const RemoteMarkdownDocumentBody({
    required this.remotePath,
    required this.text,
    required this.actions,
    this.controller,
    this.onRefresh,
    this.imageGeneration = 0,
    super.key,
  });

  /// Absolute remote path of the document.
  final String remotePath;

  /// Markdown source.
  final String text;

  /// Changing this reloads every image.
  final int imageGeneration;

  /// Link, image and folder actions.
  final RemoteMarkdownDocumentActions actions;

  /// Exposes headings and scrolling.
  final MarkdownDocumentController? controller;

  /// Enables pull to refresh.
  final RefreshCallback? onRefresh;

  @override
  Widget build(BuildContext context) {
    final directory = parentSftpPath(remotePath);
    return MarkdownDocumentView(
      data: text,
      documentPath: remotePath,
      controller: controller,
      onRefresh: onRefresh,
      imageGeneration: imageGeneration,
      loadImage: actions.loadImage,
      onOpenImage: actions.openImage == null
          ? null
          : (image) => actions.openImage!(context, image),
      onOpenLink: (target) => _openLink(context, target),
      onMissingAnchor: (fragment) => _showMessage(
        context,
        'No heading named "#$fragment" in this document',
      ),
      header: _DocumentRunningHead(
        label: actions.describeDirectory?.call(directory) ?? directory,
      ),
    );
  }

  void _openLink(BuildContext context, MarkdownLinkTarget target) {
    switch (target) {
      case MarkdownExternalTarget(:final uri):
        unawaited(launchAcpLink(uri.toString()));
      case final MarkdownRemotePathTarget remote:
        unawaited(_openRemote(context, remote));
      case MarkdownUnsupportedTarget(:final href):
        _showMessage(context, unsupportedMarkdownLinkMessage(href));
      case MarkdownAnchorTarget():
        // The document view scrolls to anchors itself.
        break;
    }
  }

  Future<void> _openRemote(
    BuildContext context,
    MarkdownRemotePathTarget target,
  ) async {
    final progress = _RemoteMarkdownProgress.maybeOf(context);
    progress?.start();
    try {
      await actions.openRemotePath(target, documentPath: remotePath);
    } finally {
      progress?.stop();
    }
  }
}

/// Message for a link the rendered view will not follow.
String unsupportedMarkdownLinkMessage(String href) {
  final scheme = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.\-]*):')
      .firstMatch(href.trim())
      ?.group(1);
  return scheme == null
      ? 'This link has no target to open'
      : 'MonkeySSH does not open $scheme: links';
}

void _showMessage(BuildContext context, String message) {
  ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

/// Full-screen rendered view of a Markdown file on the host.
class RemoteMarkdownViewerScreen extends StatefulWidget {
  /// Creates a viewer.
  const RemoteMarkdownViewerScreen({
    required this.remotePath,
    required this.initialText,
    required this.actions,
    required this.reload,
    this.edit,
    this.initialFragment,
    this.closeButton = true,
    super.key,
  });

  /// Absolute remote path of the document.
  final String remotePath;

  /// Markdown source read when the viewer opened.
  final String initialText;

  /// Link, image and folder actions.
  final RemoteMarkdownDocumentActions actions;

  /// Reads the document from the host again.
  final Future<String> Function() reload;

  /// Opens the document in the editor and reports whether it was saved.
  final Future<bool> Function()? edit;

  /// Heading to scroll to once the document is laid out.
  final String? initialFragment;

  /// Whether the leading button closes the viewer (the first document) or
  /// goes back (a document reached through a link).
  final bool closeButton;

  @override
  State<RemoteMarkdownViewerScreen> createState() =>
      _RemoteMarkdownViewerScreenState();
}

class _RemoteMarkdownViewerScreenState
    extends State<RemoteMarkdownViewerScreen> {
  final _documentController = MarkdownDocumentController();
  late String _text = widget.initialText;
  int _imageGeneration = 0;
  int _pendingWork = 0;
  bool _editing = false;

  @override
  void initState() {
    super.initState();
    _documentController.addListener(_handleDocumentChanged);
    final fragment = widget.initialFragment;
    if (fragment != null && fragment.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) {
          return;
        }
        final matched = await _documentController.scrollToFragment(fragment);
        if (!matched && mounted) {
          _showMessage(
            context,
            'No heading named "#$fragment" in ${_fileName()}',
          );
        }
      });
    }
  }

  @override
  void dispose() {
    _documentController
      ..removeListener(_handleDocumentChanged)
      ..dispose();
    super.dispose();
  }

  void _handleDocumentChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  String _fileName() => path.posix.basename(widget.remotePath);

  void _startWork() => setState(() => _pendingWork++);

  void _stopWork() {
    if (mounted) {
      setState(() => _pendingWork--);
    }
  }

  Future<void> _reload() async {
    try {
      final text = await widget.reload();
      if (mounted) {
        setState(() {
          _text = text;
          _imageGeneration++;
        });
      }
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'sftp.markdown',
        'reload_failed',
        fields: {'errorType': error.runtimeType},
      );
      if (mounted) {
        _showMessage(
          context,
          error is RemoteMarkdownReadException
              ? error.message
              : 'Could not reload ${_fileName()}. Check the connection and '
                    'try again.',
        );
      }
    }
  }

  Future<void> _edit() async {
    final edit = widget.edit;
    if (edit == null || _editing) {
      return;
    }
    setState(() => _editing = true);
    try {
      final saved = await edit();
      if (saved && mounted) {
        await _reload();
      }
    } finally {
      if (mounted) {
        setState(() => _editing = false);
      }
    }
  }

  Future<void> _showContents() async {
    final headings = _documentController.headings;
    if (headings.isEmpty) {
      return;
    }
    final current = _documentController.currentHeadingIndex();
    final index = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (context) =>
          _ContentsSheet(headings: headings, currentIndex: current),
    );
    if (index != null && mounted) {
      await _documentController.scrollToHeading(index);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final headings = _documentController.headings;
    return _RemoteMarkdownProgress(
      start: _startWork,
      stop: _stopWork,
      child: Scaffold(
        appBar: VerticalBarAppBar(
          AppBar(
            leading: widget.closeButton
                ? IconButton(
                    icon: const Icon(Icons.close),
                    tooltip: 'Close',
                    onPressed: () =>
                        unawaited(Navigator.of(context).maybePop()),
                  )
                : null,
            title: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Text(_fileName()),
            ),
            actions: [
              if (headings.length > 1)
                IconButton(
                  icon: const Icon(Icons.toc),
                  tooltip: 'Contents',
                  onPressed: () => unawaited(_showContents()),
                ),
              if (widget.edit != null)
                TextButton(
                  onPressed: _editing ? null : () => unawaited(_edit()),
                  child: const Text('Edit'),
                ),
            ],
            bottom: PreferredSize(
              preferredSize: const Size.fromHeight(2),
              child: _pendingWork > 0
                  ? LinearProgressIndicator(
                      minHeight: 2,
                      backgroundColor: Colors.transparent,
                      color: theme.colorScheme.primary,
                    )
                  : const SizedBox(height: 2),
            ),
          ),
        ),
        body: RemoteMarkdownDocumentBody(
          remotePath: widget.remotePath,
          text: _text,
          actions: widget.actions,
          controller: _documentController,
          onRefresh: _reload,
          imageGeneration: _imageGeneration,
        ),
      ),
    );
  }
}

/// A read refused with a message the reader can act on.
class RemoteMarkdownReadException implements Exception {
  /// Creates a read failure.
  const RemoteMarkdownReadException(this.message);

  /// What went wrong and what to do.
  final String message;

  @override
  String toString() => message;
}

/// Lets links deep in the document show the viewer's progress bar while the
/// browser resolves them.
class _RemoteMarkdownProgress extends InheritedWidget {
  const _RemoteMarkdownProgress({
    required this.start,
    required this.stop,
    required super.child,
  });

  final VoidCallback start;
  final VoidCallback stop;

  static _RemoteMarkdownProgress? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_RemoteMarkdownProgress>();

  @override
  bool updateShouldNotify(_RemoteMarkdownProgress oldWidget) => false;
}

/// The folder the document lives in, set as a quiet mono line above it.
class _DocumentRunningHead extends StatelessWidget {
  const _DocumentRunningHead({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted =
        theme.textTheme.bodyMedium?.color ?? theme.colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Semantics(
        label: 'Folder $label',
        excludeSemantics: true,
        child: Row(
          children: [
            Icon(Icons.folder_outlined, size: 14, color: muted),
            const SizedBox(width: 6),
            Expanded(
              // A long path scrolls, starting at its end: the folder the
              // document is in matters more than the ones above it.
              child: LayoutBuilder(
                builder: (context, constraints) => SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  reverse: true,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minWidth: constraints.maxWidth),
                    child: Text(
                      label,
                      maxLines: 1,
                      style: FluttyTheme.monoStyle.copyWith(
                        fontSize: 12,
                        color: muted,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ContentsSheet extends StatelessWidget {
  const _ContentsSheet({required this.headings, required this.currentIndex});

  final List<MarkdownDocumentHeading> headings;
  final int? currentIndex;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodyMedium?.color ?? scheme.onSurfaceVariant;
    final topLevel = headings
        .map((heading) => heading.level)
        .reduce((a, b) => a < b ? a : b);
    final maxHeight = MediaQuery.sizeOf(context).height * 0.7;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(
                'contents',
                style: FluttyTheme.displayMono(fontSize: 16, color: muted),
              ),
            ),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                padding: const EdgeInsets.only(bottom: 8),
                itemCount: headings.length,
                itemBuilder: (context, index) {
                  final heading = headings[index];
                  final depth = (heading.level - topLevel).clamp(0, 4);
                  final current = index == currentIndex;
                  return InkWell(
                    onTap: () => Navigator.of(context).pop(index),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 44),
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(
                          24.0 + depth * 16,
                          10,
                          24,
                          10,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                heading.text.isEmpty
                                    ? '(untitled)'
                                    : heading.text,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                // Weight marks where the reader is; color
                                // alone sets the top level apart.
                                style: theme.textTheme.bodyLarge?.copyWith(
                                  fontSize: 15,
                                  fontWeight: current
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                  color: depth == 0 || current
                                      ? scheme.onSurface
                                      : muted,
                                ),
                              ),
                            ),
                            if (current) ...[
                              const SizedBox(width: 12),
                              Semantics(
                                label: 'You are here',
                                child: const CursorBlock(
                                  size: 14,
                                  blink: false,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
