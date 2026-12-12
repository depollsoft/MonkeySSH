part of 'sftp_screen.dart';

/// How far up from a document the browser looks for a `.git` folder when a
/// `/`-rooted link names a missing host path.
const _markdownRepositoryRootSearchDepth = 16;

/// How long one image read over SFTP may take before it gives up its load
/// slot, so a stalled read cannot hold back the images after it.
const _markdownImageReadTimeout = Duration(seconds: 30);

/// On initial open we can fall back to source. Refreshing an existing
/// rendered view instead reports the limit and preserves the previous view.
class _MarkdownTooLarge extends RemoteMarkdownReadException {
  const _MarkdownTooLarge(super.message);
}

/// Rendered Markdown documents: opening one, following its links, loading its
/// images, and the editor's preview of one.
extension _SftpScreenMarkdown on _SftpScreenState {
  RemoteMarkdownDocumentActions get _markdownDocumentActions =>
      RemoteMarkdownDocumentActions(
        loadImage: _loadMarkdownImage,
        openRemotePath: _openMarkdownLink,
        openImage: _openMarkdownImage,
        describeDirectory: _describeMarkdownDirectory,
      );

  /// Renders the unsaved text of a Markdown file the editor has open.
  RemoteEditorPreviewBuilder? _markdownPreviewBuilder(String remotePath) =>
      isMarkdownFileName(remotePath)
      ? (context, text) => RemoteMarkdownDocumentBody(
          remotePath: remotePath,
          text: text,
          actions: _markdownDocumentActions,
        )
      : null;

  String _describeMarkdownDirectory(String directory) {
    final home = _homeDirectoryPath;
    if (home == null || home == '/') {
      return directory;
    }
    if (directory == home) {
      return '~';
    }
    return directory.startsWith('$home/')
        ? '~${directory.substring(home.length)}'
        : directory;
  }

  /// Reads a Markdown file for the rendered view, refusing files it cannot
  /// show with a message that says why.
  Future<String> _readMarkdownText(String remotePath, {int? knownSize}) async {
    if (_sftp == null) {
      throw const RemoteMarkdownReadException(
        'The SFTP session is closed. Reconnect and try again.',
      );
    }
    final preflight = resolveSftpMarkdownViewBlockMessage(
      byteCount: knownSize ?? 0,
    );
    if (preflight != null) {
      throw _MarkdownTooLarge(preflight);
    }
    final bytes = await _readFileBytes(remotePath, maxSftpWholeTextBytes + 1);
    final blocked = resolveSftpMarkdownViewBlockMessage(
      byteCount: bytes.length,
      loadedBytes: bytes,
    );
    if (blocked != null) {
      if (bytes.length > maxSftpWholeTextBytes) {
        throw _MarkdownTooLarge(blocked);
      }
      throw RemoteMarkdownReadException(blocked);
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  /// Opens [file] rendered. A file reached through a link in another
  /// document opens as the next page, so Back returns to that document.
  Future<void> _openMarkdownFile(
    SftpName file, {
    String? directory,
    String? fragment,
    bool fromLink = false,
  }) async {
    if (_sftp == null) {
      return;
    }
    final folder = directory ?? _currentPath;
    final remotePath = joinRemotePath(folder, file.filename);
    final String text;
    try {
      text = await _readMarkdownText(remotePath, knownSize: file.attr.size);
    } on _MarkdownTooLarge {
      if (mounted) {
        await _editFromDocument(file, folder);
      }
      return;
    } on RemoteMarkdownReadException catch (error) {
      _showMessage(error.message);
      return;
    } on Object catch (error) {
      if (error is! Exception && !isExpectedSshOperationError(error)) {
        rethrow;
      }
      _showSftpFailureSnackBar(
        message:
            'Could not open "${file.filename}". Check the connection and '
            'try again.',
        eventName: 'markdown_open_failed',
        error: error,
      );
      return;
    }
    if (!mounted) {
      return;
    }
    _markdownSessionCount++;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        fullscreenDialog: !fromLink,
        builder: (context) => RemoteMarkdownViewerScreen(
          remotePath: remotePath,
          initialText: text,
          actions: _markdownDocumentActions,
          // A refresh also reloads images: the files behind them may have
          // changed even when the document's text has not.
          reload: () {
            _markdownImageCache.clear();
            return _readMarkdownText(remotePath);
          },
          // The size the listing reported goes stale once the file is
          // edited; the editor checks what it reads.
          edit: () => _editFromDocument(
            SftpName(
              filename: file.filename,
              longname: '',
              attr: SftpFileAttrs(),
            ),
            folder,
          ),
          initialFragment: fragment,
          closeButton: !fromLink,
        ),
      ),
    );
    _endMarkdownSession();
  }

  /// Forgets loaded images once no document or preview is left to show them.
  void _endMarkdownSession() {
    _markdownSessionCount--;
    if (_markdownSessionCount <= 0) {
      _markdownSessionCount = 0;
      _markdownImageCache.clear();
    }
  }

  /// Opens the editor from a rendered document. Returns whether it saved.
  Future<bool> _editFromDocument(
    SftpName file,
    String directory, {
    RemoteEditorPreviewBuilder? previewBuilder,
  }) async {
    // Saving could collide with a running batch, as in the browser.
    if (_batchProgress case final progress?) {
      _showMessage(
        'Files open for editing once ${progress.verb.toLowerCase()} '
        'finishes.',
      );
      return false;
    }
    return _editTextFile(
      file,
      directory: directory,
      previewBuilder: previewBuilder,
    );
  }

  /// Follows a link from [documentPath] to a file or folder on the host.
  Future<void> _openMarkdownLink(
    MarkdownRemotePathTarget target, {
    required String documentPath,
  }) async {
    final sftp = _sftp;
    if (sftp == null) {
      _showMessage('The SFTP session is closed. Reconnect and try again.');
      return;
    }
    var remotePath = target.path;
    SftpFileAttrs? attrs;
    try {
      attrs = await _statOrNull(sftp, remotePath);
      if (attrs == null && target.rootRelative) {
        final fromRoot = await _repositoryRootPath(
          sftp,
          target.path,
          documentPath: documentPath,
        );
        if (fromRoot != null) {
          attrs = await _statOrNull(sftp, fromRoot);
          if (attrs != null) {
            remotePath = fromRoot;
          }
        }
      }
    } on Object catch (error) {
      if (error is! Exception && !isExpectedSshOperationError(error)) {
        rethrow;
      }
      _showSftpFailureSnackBar(
        message: error is TimeoutException
            ? sftpTimeoutMessage('opening the link')
            : 'Could not open the link. Check the connection and try again.',
        eventName: 'markdown_link_failed',
        error: error,
      );
      return;
    }
    if (!mounted) {
      return;
    }
    if (attrs == null) {
      final relative = path.posix.relative(
        target.path,
        from: parentSftpPath(documentPath),
      );
      _showMessage(
        'Nothing at "${relative.startsWith('../../..') ? target.path : relative}" '
        'on this host',
      );
      return;
    }
    if (attrs.isDirectory) {
      _openDirectoryFromDocument(remotePath);
      return;
    }
    final fileName = path.posix.basename(remotePath);
    final directory = parentSftpPath(remotePath);
    final file = SftpName(filename: fileName, longname: '', attr: attrs);
    switch (resolveSftpFileTapIntent(isDirectory: false, filename: fileName)) {
      case SftpFileTapIntent.navigate:
        return;
      case SftpFileTapIntent.preview:
        await _previewImageFile(file, directory: directory);
      case SftpFileTapIntent.previewVideo:
        await _previewVideoFile(file, directory: directory);
      case SftpFileTapIntent.readMarkdown:
        await _openMarkdownFile(
          file,
          directory: directory,
          fragment: target.fragment,
          fromLink: true,
        );
      case SftpFileTapIntent.edit:
        await _editFromDocument(
          file,
          directory,
          previewBuilder: _htmlPreviewBuilder(
            remotePath,
            fragment: target.fragment,
          ),
        );
    }
  }

  /// Closes the documents and shows [directory] in the browser.
  void _openDirectoryFromDocument(String directory) {
    if (_openEditorCount > 0) {
      // Leaving would close the editor under its unsaved-changes guard.
      _showMessage(
        'Close the editor to open '
        '"${_describeMarkdownDirectory(directory)}" in the browser',
      );
      return;
    }
    final browserRoute = ModalRoute.of(context);
    Navigator.of(context)
        .popUntil((route) => route == browserRoute || route.isFirst);
    unawaited(_navigateTo(directory));
  }

  Future<SftpFileAttrs?> _statOrNull(SftpClient sftp, String remotePath) async {
    try {
      return await withSftpOperationTimeout(sftp.stat(remotePath));
    } on SftpStatusError catch (error) {
      if (error.code == SftpStatusCode.noSuchFile) {
        return null;
      }
      rethrow;
    }
  }

  /// [rootedPath] read from the root of the git repository that holds
  /// [documentPath], the way GitHub reads a link that starts with `/`.
  Future<String?> _repositoryRootPath(
    SftpClient sftp,
    String rootedPath, {
    required String documentPath,
  }) async {
    var directory = parentSftpPath(documentPath);
    for (var depth = 0; depth < _markdownRepositoryRootSearchDepth; depth++) {
      if (isSftpPathRoot(directory)) {
        return null;
      }
      if (await _statOrNull(sftp, joinRemotePath(directory, '.git')) != null) {
        return joinRemotePath(directory, rootedPath);
      }
      directory = parentSftpPath(directory);
    }
    return null;
  }

  Future<Uint8List?> _loadMarkdownImage(MarkdownImageSource source) =>
      _markdownImageCache.load(source.cacheKey, () async {
        switch (source) {
          case MarkdownRemoteImageSource():
            return _readMarkdownRemoteImage(source);
          case MarkdownWebImageSource(:final uri):
            return fetchWebImageBytes(uri);
          case MarkdownDataImageSource(:final uri):
            try {
              return uri.data?.contentAsBytes();
            } on FormatException {
              return null;
            }
        }
      });

  Future<Uint8List?> _readMarkdownRemoteImage(
    MarkdownRemoteImageSource source,
  ) async {
    final sftp = _sftp;
    if (sftp == null) {
      return null;
    }
    Future<Uint8List?> read(String remotePath) async {
      final bytes = await withSftpOperationTimeout(
        _readFileBytes(remotePath, maxSftpPreviewBytes + 1),
        timeout: _markdownImageReadTimeout,
      );
      return bytes.length > maxSftpPreviewBytes ? null : bytes;
    }

    try {
      return await read(source.path);
    } on SftpStatusError catch (error) {
      final from = source.rootRelativeFrom;
      if (error.code != SftpStatusCode.noSuchFile || from == null) {
        return null;
      }
      final fromRoot = await _repositoryRootPath(
        sftp,
        source.path,
        documentPath: from,
      );
      return fromRoot == null ? null : await read(fromRoot);
    } on Object catch (error) {
      if (error is! Exception && !isExpectedSshOperationError(error)) {
        rethrow;
      }
      DiagnosticsLogService.instance.warning(
        'sftp.markdown',
        'image_failed',
        fields: {'errorType': error.runtimeType},
      );
      return null;
    }
  }

  void _openMarkdownImage(
    BuildContext context,
    MarkdownDocumentOpenedImage image,
  ) {
    final title = switch (image.source) {
      MarkdownRemoteImageSource(path: final remotePath) => remotePath,
      MarkdownWebImageSource(:final uri) => uri.toString(),
      MarkdownDataImageSource() => image.label ?? 'Embedded image',
    };
    final pixelSize = image.pixelSize;
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute(
          fullscreenDialog: true,
          builder: (context) => _RemoteImageViewerScreen(
            remotePath: title,
            bytes: image.bytes,
            isSvg: image.isSvg,
            decodeSize: pixelSize == null
                ? null
                : boundedImageDecodeSize(pixelSize),
          ),
        ),
      ),
    );
  }
}

/// Images rendered documents loaded, kept while a document is open so
/// scrolling and the editor's preview do not fetch them again.
class _MarkdownImageCache {
  static const _budgetBytes = 48 * 1024 * 1024;
  static const _maxConcurrentLoads = 4;

  /// Encoded bytes handed out while documents are open. Every rendered image
  /// keeps its bytes, offscreen ones included, so once a document set has
  /// taken this much, further images show their alt text instead.
  static const _deliveredBudgetBytes = 96 * 1024 * 1024;

  final _entries = <String, Future<Uint8List?>>{};
  final _sizes = <String, int>{};
  final _waiting = Queue<Completer<void>>();
  var _retainedBytes = 0;
  var _deliveredBytes = 0;
  var _activeLoads = 0;
  var _generation = 0;

  Future<Uint8List?> load(String key, Future<Uint8List?> Function() fetch) {
    final existing = _entries[key];
    if (existing != null) {
      return existing;
    }
    final generation = _generation;
    final future = _limited(fetch, generation).then<Uint8List?>(
      (bytes) {
        if (generation != _generation) {
          return bytes;
        }
        if (bytes == null) {
          // A failure is not remembered, so reopening the document retries.
          _entries.remove(key);
          return null;
        }
        if (_deliveredBytes + bytes.length > _deliveredBudgetBytes) {
          _entries.remove(key);
          return null;
        }
        _deliveredBytes += bytes.length;
        _sizes[key] = bytes.length;
        _retainedBytes += bytes.length;
        _evict(keep: key);
        return bytes;
      },
      onError: (Object _) {
        if (generation == _generation) {
          _entries.remove(key);
        }
        return null;
      },
    );
    _entries[key] = future;
    return future;
  }

  /// Forgets every image. Loads still waiting for a slot give up instead of
  /// fetching for a document that is gone.
  void clear() {
    _generation++;
    _entries.clear();
    _sizes.clear();
    _retainedBytes = 0;
    _deliveredBytes = 0;
    while (_waiting.isNotEmpty) {
      _waiting.removeFirst().complete();
    }
  }

  void _evict({required String keep}) {
    while (_retainedBytes > _budgetBytes && _sizes.length > 1) {
      final oldest = _sizes.keys.firstWhere(
        (key) => key != keep,
        orElse: () => keep,
      );
      if (oldest == keep) {
        return;
      }
      _retainedBytes -= _sizes.remove(oldest)!;
      _entries.remove(oldest);
    }
  }

  Future<Uint8List?> _limited(
    Future<Uint8List?> Function() fetch,
    int generation,
  ) async {
    while (true) {
      if (generation != _generation) {
        _wakeNext();
        return null;
      }
      if (_activeLoads < _maxConcurrentLoads) {
        break;
      }
      final turn = Completer<void>();
      _waiting.add(turn);
      await turn.future;
    }
    _activeLoads++;
    try {
      return await fetch();
    } finally {
      _activeLoads--;
      _wakeNext();
    }
  }

  void _wakeNext() {
    if (_activeLoads < _maxConcurrentLoads && _waiting.isNotEmpty) {
      _waiting.removeFirst().complete();
    }
  }
}
