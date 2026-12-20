part of 'sftp_screen.dart';

/// Never act on a sibling until the current document has actually popped,
/// including any editor save/discard guard.
class _DocumentAction {
  const _DocumentAction(this.request, [this.run]);
  final int request;
  final VoidCallback? run;
}

extension _SftpDocuments on _SftpScreenState {
  /// A wide document reuses the current directory snapshot. Never list an
  /// extra directory for a deep link, a picker or a link inside a document.
  Future<Object?> _showDocument({
    required String directory,
    required String fileName,
    required Widget document,
    bool fullscreenDialog = true,
  }) async {
    final route = ModalRoute.of(context);
    final targetPath = joinRemotePath(directory, fileName);
    final preview = _folderPreview;
    // Editing this preview is one level deeper in the same workspace.
    // Other links opened from the document stay on their own route.
    final editingPreview =
        document is RemoteTextEditorScreen &&
        preview != null &&
        preview.path == targetPath &&
        preview.route.isCurrent;
    final showFolder =
        editingPreview ||
        (route?.isCurrent == true &&
            !widget.openInEditor &&
            !_selectionActive &&
            !_batchRunning &&
            _movingFiles == null &&
            _currentPath == directory &&
            _files.isNotEmpty);
    var loading = false;
    var failed = false;

    bool isCurrent(int request) =>
        mounted &&
        request == _directoryRequest &&
        !_selectionActive &&
        !_batchRunning &&
        _movingFiles == null;

    // The original file browser owns sorting, hidden files, history, refresh
    // and reconnects. The editor's save target remains its original full path.
    Widget workspace(BuildContext pane, StateSetter rebuild) {
      if (!mounted) return document;

      final request = _directoryRequest;
      void leaveFor([VoidCallback? action]) {
        if (!pane.mounted ||
            loading ||
            !isCurrent(request) ||
            ModalRoute.isCurrentOf(pane) != true) {
          return;
        }
        unawaited(
          Navigator.of(pane)
              .maybePop<Object?>(_DocumentAction(request, action)),
        );
      }

      Future<void> browse(String path) async {
        if (loading || !isCurrent(request)) return;
        rebuild(() {
          loading = true;
          failed = false;
        });
        final ok = await _loadDirectory(
          path,
          nextHistory: path == _currentPath
              ? null
              : pushSftpPathHistory(_pathHistory, path),
          showError: false,
        );
        if (!pane.mounted || !mounted) return;
        rebuild(() {
          loading = false;
          failed = !ok;
        });
      }

      final path = _currentPath;
      return _DocumentWorkspace(
        folder: _SiblingList(
          key: ValueKey(path),
          directory: _displaySftpPath(path),
          // The pane has its own filter. Keep the browser's sort and
          // hidden-file settings without pre-filtering its search results.
          files: _filesForFilter(''),
          current: directory == path ? fileName : null,
          host: _hostLabel,
          shareBar: _sharedUpload(
            pane,
            owner: route,
            blocked: loading || failed,
          ),
          loading: loading,
          failed: failed,
          onBack: leaveFor,
          onUp: isSftpPathRoot(path)
              ? null
              : () => unawaited(browse(parentRemotePath(path))),
          onRefresh: () => unawaited(browse(path)),
          onOptions: (file) {
            if (!isCurrent(request) || loading || path != _currentPath) return;
            _showFileOptions(file, onChoose: leaveFor);
          },
          onOpen: (file) {
            if (loading || path != _currentPath) return;
            if (file.attr.isDirectory) {
              unawaited(browse(joinRemotePath(path, file.filename)));
            } else {
              leaveFor(() => _handleFileTap(file, directory: path));
            }
          },
        ),
        child: document,
      );
    }

    final documentRoute = MaterialPageRoute<Object?>(
      fullscreenDialog: fullscreenDialog,
      builder: (_) => showFolder
          ? ValueListenableBuilder<int>(
              valueListenable: _folderRevision,
              builder: (_, _, _) => StatefulBuilder(builder: workspace),
            )
          : document,
    );
    final ownsPreview = showFolder && document is RemoteMarkdownViewerScreen;
    if (ownsPreview) {
      _folderPreview = (path: targetPath, route: documentRoute);
    }
    final navigator = Navigator.of(context);
    final Object? result;
    try {
      result = await navigator.push<Object?>(documentRoute);
    } finally {
      if (_folderPreview?.route == documentRoute) _folderPreview = null;
    }
    if (result is! _DocumentAction) return result;
    // After the editor has allowed the switch, carry the operation through
    // its read-only preview. An ordinary Back still returns to that preview.
    if (!isCurrent(result.request)) return null;
    if (editingPreview && preview.route.isCurrent) {
      await navigator.maybePop<Object?>(result);
    } else if (route?.isCurrent == true) {
      result.run?.call();
    }
    return null;
  }
}

/// Keeps one document element through split-view, folder and hinge changes.
class _DocumentWorkspace extends StatelessWidget {
  const _DocumentWorkspace({required this.folder, required this.child});
  final Widget folder;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final size = media.size;
    final fold = resolveDisplayFold(media);
    final book = fold != null && fold.isVertical;
    final wide =
        fold == null &&
        size.width - media.padding.horizontal >= 820 &&
        size.height >= 440;
    final split = wide || book;
    final width = !split
        ? 0.0
        : book
        ? fold.leadingPageExtent
        : (size.width * .35).clamp(300.0, 420.0) + media.padding.left;
    final rightStart = book ? fold.trailingPageStart : width;
    return Row(
      textDirection: TextDirection.ltr,
      children: [
        if (split)
          SizedBox(
            width: width,
            child: MediaQuery(
              data: displayFoldPageMediaQuery(
                media,
                Rect.fromLTWH(0, 0, width, size.height),
              ),
              child: folder,
            ),
          ),
        if (book) SizedBox(width: fold.thickness),
        Expanded(
          key: const ValueKey('sftp-document-pane'),
          child: MediaQuery(
            data: split
                ? displayFoldPageMediaQuery(
                    media,
                    Rect.fromLTRB(rightStart, 0, size.width, size.height),
                  )
                : media,
            child: child,
          ),
        ),
      ],
    );
  }
}

class _SiblingList extends StatefulWidget {
  const _SiblingList({
    required this.directory,
    required this.files,
    required this.current,
    required this.host,
    required this.shareBar,
    required this.loading,
    required this.failed,
    required this.onBack,
    required this.onUp,
    required this.onRefresh,
    required this.onOpen,
    required this.onOptions,
    super.key,
  });
  final String directory;
  final List<SftpName> files;
  final String? current;
  final bool loading;
  final bool failed;
  final VoidCallback onBack;
  final VoidCallback? onUp;
  final VoidCallback onRefresh;
  final ValueChanged<SftpName> onOpen;
  final ValueChanged<SftpName> onOptions;
  final String? host;
  final Widget? shareBar;

  @override
  State<_SiblingList> createState() => _SiblingListState();
}

class _SiblingListState extends State<_SiblingList> {
  String? _filter;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final query = _filter?.trim().toLowerCase() ?? '';
    final files = query.isEmpty
        ? widget.files
        : widget.files
              .where((file) => file.filename.toLowerCase().contains(query))
              .toList(growable: false);
    return Material(
      key: const ValueKey('sftp-siblings'),
      color: scheme.surface,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(right: BorderSide(color: scheme.outline)),
        ),
        child: SafeArea(
          minimum: EdgeInsets.only(
            bottom: MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(10, 4, 8, 4),
                child: Row(
                  children: [
                    IconButton(
                      tooltip: 'Back to file browser',
                      icon: const Icon(Icons.arrow_back),
                      onPressed: widget.onBack,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: _filter != null
                          ? TextField(
                              autofocus: true,
                              autocorrect: false,
                              enableSuggestions: false,
                              onChanged: (value) =>
                                  setState(() => _filter = value),
                              decoration: const InputDecoration(
                                isDense: true,
                                hintText: 'Filter files',
                              ),
                            )
                          : Text(
                              'Files',
                              style: FluttyTheme.displayMono(
                                fontSize: 19,
                                color: scheme.onSurface,
                              ),
                            ),
                    ),
                    if (_filter == null)
                      IconButton(
                        tooltip: 'Refresh folder',
                        icon: const Icon(Icons.refresh),
                        onPressed: widget.loading ? null : widget.onRefresh,
                      ),
                    IconButton(
                      tooltip: _filter == null
                          ? 'Filter files'
                          : 'Close filter',
                      icon: Icon(_filter == null ? Icons.search : Icons.close),
                      onPressed: () =>
                          setState(() => _filter = _filter == null ? '' : null),
                    ),
                  ],
                ),
              ),
              Divider(height: 1, color: scheme.outlineVariant),
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 10, end: 16),
                child: Row(
                  children: [
                    IconButton(
                      tooltip: 'Parent folder',
                      icon: const Icon(Icons.arrow_upward, size: 20),
                      onPressed: widget.loading ? null : widget.onUp,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        reverse: true,
                        child: Text(
                          [?widget.host, widget.directory].join(' · '),
                          style: FluttyTheme.monoStyle.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (widget.loading)
                const LinearProgressIndicator(minHeight: 2)
              else
                Divider(height: 1, color: scheme.outlineVariant),
              if (widget.failed)
                Padding(
                  padding: const EdgeInsets.all(10),
                  child: Text(
                    'Could not load the folder. Try again.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.error,
                    ),
                  ),
                ),
              Expanded(
                child: files.isEmpty
                    ? Center(
                        child: Text(
                          query.isEmpty ? 'Empty folder' : 'No matching files',
                        ),
                      )
                    : ListView.builder(
                        primary: false,
                        padding: const EdgeInsets.fromLTRB(8, 8, 8, 16),
                        itemCount: files.length,
                        itemBuilder: (context, index) {
                          final file = files[index];
                          final selected = file.filename == widget.current;
                          return Semantics(
                            selected: selected,
                            child: _FileListTile(
                              file: file,
                              highlightQuery: query,
                              isHighlighted: selected,
                              onShowOptions: () => widget.onOptions(file),
                              onLongPress: () => widget.onOptions(file),
                              onTap: () {
                                if (!selected) widget.onOpen(file);
                              },
                            ),
                          );
                        },
                      ),
              ),
              if (widget.shareBar case final bar?)
                // Keep the pane divider visible beside the upload controls.
                Padding(padding: const EdgeInsets.only(right: 1), child: bar),
            ],
          ),
        ),
      ),
    );
  }
}
