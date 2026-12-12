// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/socks_browser_proxy_service.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

/// Drives WebView callbacks without a native browser. The HTTP server has
/// separate tests against real sockets, outside the widget test clock.
class PreviewWebView extends WebViewPlatform {
  final controllers = <PreviewController>[];

  Future<void> run(Future<void> Function() body) async {
    final previous = WebViewPlatform.instance;
    WebViewPlatform.instance = this;
    const channel = MethodChannel(SocksBrowserProxyService.channelName);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          ..setMockMethodCallHandler(channel, (_) async => null);
    try {
      await IOOverrides.runZoned(
        body,
        serverSocketBind: (
          _,
          _, {
          backlog = 0,
          v6Only = false,
          shared = false,
        }) async => _Socket(),
      );
    } finally {
      messenger.setMockMethodCallHandler(channel, null);
      if (previous != null) WebViewPlatform.instance = previous;
    }
  }

  @override
  PlatformWebViewController createPlatformWebViewController(
    PlatformWebViewControllerCreationParams params,
  ) {
    final controller = PreviewController();
    controllers.add(controller);
    return controller;
  }

  @override
  PlatformNavigationDelegate createPlatformNavigationDelegate(
    PlatformNavigationDelegateCreationParams params,
  ) => controllers.last.delegate;

  @override
  PlatformWebViewWidget createPlatformWebViewWidget(
    PlatformWebViewWidgetCreationParams params,
  ) => _View(params);
}

class PreviewController extends Fake
    with MockPlatformInterfaceMixin
    implements PlatformWebViewController {
  final delegate = PreviewDelegate();
  final requests = <Uri>[];
  JavaScriptMode? mode;
  int reloads = 0;

  @override
  Future<void> setJavaScriptMode(JavaScriptMode mode) async => this.mode = mode;

  @override
  Future<void> loadRequest(LoadRequestParams params) async {
    requests.add(params.uri);
    delegate.finished(params.uri.toString());
  }

  @override
  Future<bool> canGoBack() async => requests.length > 1;

  @override
  Future<bool> canGoForward() async => false;

  @override
  Future<void> goBack() async {
    requests.removeLast();
    delegate.finished(requests.last.toString());
  }

  @override
  Future<void> reload() async {
    reloads++;
    delegate.finished(requests.last.toString());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

class PreviewDelegate extends Fake
    with MockPlatformInterfaceMixin
    implements PlatformNavigationDelegate {
  late NavigationRequestCallback navigate;
  late PageEventCallback finished;

  @override
  Future<void> setOnNavigationRequest(
    NavigationRequestCallback callback,
  ) async {
    navigate = callback;
  }

  @override
  Future<void> setOnPageFinished(PageEventCallback callback) async {
    finished = callback;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

class _View extends PlatformWebViewWidget {
  _View(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

class _Socket extends Stream<Socket> implements ServerSocket {
  @override
  int get port => 12345;

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => const Stream<Socket>.empty().listen(onData);

  @override
  Future<ServerSocket> close() async => this;
}
