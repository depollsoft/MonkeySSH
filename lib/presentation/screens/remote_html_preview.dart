import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;
import 'package:webview_flutter/webview_flutter.dart';

import '../../domain/services/sftp_html_preview_server.dart';
import '../../domain/services/socks_browser_proxy_service.dart';
import '../widgets/brand_error_state.dart';
import '../widgets/system_vertical_bar.dart';
import 'sftp_browser_logic.dart';

/// A remote HTML document, either full screen or inside the source editor.
class RemoteHtmlPreview extends ConsumerStatefulWidget {
  /// Opens a saved page with browser controls and access to its source.
  const RemoteHtmlPreview({
    required this.sftp,
    required this.remotePath,
    required this.edit,
    this.fragment,
    super.key,
  }) : draft = null;

  /// Previews unsaved HTML without opening another editor.
  const RemoteHtmlPreview.editor({
    required this.sftp,
    required this.remotePath,
    required this.draft,
    super.key,
  }) : edit = null,
       fragment = null;

  /// The browser's existing SFTP channel.
  final SftpClient sftp;

  /// Entry document on the host.
  final String remotePath;

  /// Initial anchor for a link from Markdown.
  final String? fragment;

  /// Source text in editor mode.
  final String? draft;

  /// Opens the current document in the editor and reports whether it saved.
  final Future<bool> Function(String remotePath)? edit;

  @override
  ConsumerState<RemoteHtmlPreview> createState() => _RemoteHtmlPreviewState();
}

class _RemoteHtmlPreviewState extends ConsumerState<RemoteHtmlPreview> {
  SftpHtmlPreviewServer? _server;
  WebViewController? _controller;
  SocksBrowserProxyService? _directBrowser;
  String? _error;
  late String _path = widget.remotePath;
  bool _canGoBack = false;
  bool _canGoForward = false;
  bool _loading = true;
  bool _editing = false;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    try {
      final proxy = ref.read(socksBrowserProxyServiceProvider);
      await proxy.clearBeforeDirectBrowsing();
      if (!mounted) {
        proxy.endDirectBrowsing();
        return;
      }
      _directBrowser = proxy;
      final server = await SftpHtmlPreviewServer.start(
        sftp: widget.sftp,
        remotePath: widget.remotePath,
        maxBytes: maxSftpPreviewBytes,
        draft: widget.draft,
      );
      if (!mounted) {
        await server.close();
        return;
      }
      _server = server;
      final controller = WebViewController();
      await controller.setJavaScriptMode(JavaScriptMode.disabled);
      await controller.setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            if (request.url == 'about:blank' && _controller == null) {
              return NavigationDecision.navigate;
            }
            final uri = Uri.tryParse(request.url);
            if (mounted && uri != null && server.owns(uri)) {
              return NavigationDecision.navigate;
            }
            if (mounted && request.isMainFrame) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text(
                    'This preview only opens files in the SFTP folder.',
                  ),
                ),
              );
            }
            return NavigationDecision.prevent;
          },
          onPageStarted: (_) {
            if (!mounted) return;
            setState(() {
              _loading = true;
              _error = null;
            });
          },
          onUrlChange: (change) => unawaited(_updateHistory(change.url)),
          onPageFinished: (url) {
            if (!mounted) return;
            setState(() => _loading = false);
            unawaited(_updateHistory(url));
          },
          onWebResourceError: (error) {
            if (mounted && error.isForMainFrame == true) {
              setState(() => _error = 'Could not load this page.');
            }
          },
        ),
      );
      if (!mounted) return;
      setState(() => _controller = controller);
      await controller.loadRequest(
        server.entry.replace(fragment: widget.fragment),
      );
    } on SocksBrowserProxyException {
      if (mounted) {
        setState(() => _error = 'Close the SOCKS browser and try again.');
      }
    } on Object {
      _stop();
      if (mounted) {
        setState(() => _error = 'Could not start the embedded browser.');
      }
    }
  }

  Future<void> _updateHistory(String? url) async {
    final controller = _controller;
    if (controller == null || url == null) return;
    final uri = Uri.tryParse(url);
    final target = uri == null ? null : _server?.remotePath(uri);
    final back = await controller.canGoBack();
    final forward = await controller.canGoForward();
    if (mounted && controller == _controller) {
      setState(() {
        if (target != null) _path = target;
        _canGoBack = back;
        _canGoForward = forward;
      });
    }
  }

  void _stop() {
    unawaited(_server?.close());
    _server = null;
    final proxy = _directBrowser;
    final controller = _controller;
    _directBrowser = null;
    _controller = null;
    if (proxy == null) return;
    // Android can keep a WebView alive after disposal. Blank it before a
    // SOCKS browser can take over the process-wide proxy.
    if (controller == null) {
      proxy.endDirectBrowsing();
    } else {
      controller
          .loadRequest(Uri.parse('about:blank'))
          .whenComplete(proxy.endDirectBrowsing)
          .ignore();
    }
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  void _refresh() {
    setState(() {
      _error = null;
      _loading = true;
    });
    if (_controller == null) {
      unawaited(_start());
    } else {
      unawaited(_controller!.reload());
    }
  }

  Future<void> _edit() async {
    setState(() => _editing = true);
    try {
      final saved = await widget.edit!(_path);
      if (saved && mounted) _refresh();
    } finally {
      if (mounted) setState(() => _editing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final title = Text(
      path.posix.basename(_path),
      overflow: TextOverflow.ellipsis,
    );
    final controls = [
      IconButton(
        tooltip: 'Back',
        icon: const Icon(Icons.arrow_back),
        onPressed: _canGoBack ? controller?.goBack : null,
      ),
      IconButton(
        tooltip: 'Forward',
        icon: const Icon(Icons.arrow_forward),
        onPressed: _canGoForward ? controller?.goForward : null,
      ),
      IconButton(
        tooltip: 'Reload',
        icon: const Icon(Icons.refresh),
        onPressed: _loading && _error == null ? null : _refresh,
      ),
      if (widget.edit != null)
        IconButton(
          tooltip: 'Edit source',
          icon: const Icon(Icons.code),
          onPressed: !_editing && isHtmlFileName(_path) ? _edit : null,
        ),
    ];
    final body = SafeArea(
      top: false,
      child: Column(
        children: [
          if (widget.draft != null)
            Row(
              children: [
                const SizedBox(width: 16),
                Expanded(child: title),
                ...controls,
              ],
            ),
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (controller != null) WebViewWidget(controller: controller),
                if (_error case final message?)
                  ColoredBox(
                    color: Theme.of(context).colorScheme.surface,
                    child: BrandErrorState(
                      title: 'HTML preview unavailable',
                      message: message,
                      onRetry: _refresh,
                    ),
                  )
                else if (_loading)
                  const Align(
                    alignment: Alignment.topCenter,
                    child: LinearProgressIndicator(),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
    if (widget.draft != null) return body;
    return PopScope(
      canPop: !_canGoBack,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _canGoBack) unawaited(controller?.goBack());
      },
      child: Scaffold(
        appBar: VerticalBarAppBar(
          AppBar(
            leading: IconButton(
              tooltip: 'Close',
              icon: const Icon(Icons.close),
              onPressed: () => Navigator.pop(context),
            ),
            titleSpacing: 0,
            title: title,
            actions: controls,
          ),
        ),
        body: body,
      ),
    );
  }
}
