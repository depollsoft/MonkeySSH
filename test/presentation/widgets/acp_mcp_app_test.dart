import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/mcp_ui.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_composer_controller.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as ui;
import 'package:monkeyssh/presentation/widgets/acp_mcp_app_actions.dart';
import 'package:monkeyssh/presentation/widgets/acp_mcp_app_card.dart';
import 'package:monkeyssh/presentation/widgets/acp_mcp_app_surface.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_resource_text_sheet.dart';
import 'package:monkeyssh/presentation/widgets/system_vertical_bar.dart';

import '../../helpers/tooltip_finder.dart';
import '../../support/fake_acp_session_manager.dart';

class _FakeWebViewHarness {
  int mountCount = 0;
  int unmountCount = 0;
  AcpMcpAppWebViewConfig? lastConfig;
  final List<Map<String, Object?>> hostMessages = <Map<String, Object?>>[];
  final List<String> hostScripts = <String>[];

  Widget build(BuildContext context, AcpMcpAppWebViewConfig config) {
    lastConfig = config;
    return _FakeWebViewWidget(
      key: ValueKey(
        'fake-webview-${config.attachment.id}-${config.payload.uri}',
      ),
      config: config,
      onMounted: () => mountCount++,
      onUnmounted: () => unmountCount++,
      onDeliver: (message, script) {
        hostMessages.add(message);
        hostScripts.add(script);
      },
    );
  }

  Future<void> sendFromGuest(Map<String, Object?> payload) async {
    final config = lastConfig;
    if (config == null) {
      throw StateError('Fake WebView is not mounted');
    }
    await config.onGuestMessage(jsonEncode(payload));
  }

  Future<void> completeHandshake({Object id = 1}) async {
    await sendFromGuest(<String, Object?>{
      'jsonrpc': '2.0',
      'id': id,
      'method': 'ui/initialize',
      'params': <String, Object?>{
        'protocolVersion': kMcpUiProtocolVersion,
        'appInfo': <String, Object?>{'name': 'test-app', 'version': '1.0.0'},
        'appCapabilities': const <String, Object?>{},
      },
    });
    await sendFromGuest(const <String, Object?>{
      'jsonrpc': '2.0',
      'method': 'ui/notifications/initialized',
      'params': <String, Object?>{},
    });
  }
}

class _FakeWebViewWidget extends StatefulWidget {
  const _FakeWebViewWidget({
    required this.config,
    required this.onMounted,
    required this.onUnmounted,
    required this.onDeliver,
    super.key,
  });

  final AcpMcpAppWebViewConfig config;
  final VoidCallback onMounted;
  final VoidCallback onUnmounted;
  final AcpMcpAppHostMessageDeliverer onDeliver;

  @override
  State<_FakeWebViewWidget> createState() => _FakeWebViewWidgetState();
}

class _FakeWebViewWidgetState extends State<_FakeWebViewWidget> {
  @override
  void initState() {
    super.initState();
    widget.onMounted();
    widget.config.onRegisterDeliverer(widget.onDeliver);
  }

  @override
  void didUpdateWidget(covariant _FakeWebViewWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    widget.config.onRegisterDeliverer(widget.onDeliver);
  }

  @override
  void dispose() {
    widget.config.onUnregisterDeliverer?.call(widget.onDeliver);
    widget.onUnmounted();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      const SizedBox.expand(child: Center(child: Text('FAKE_MCP_WEBVIEW')));
}

class _ModelContextSessionManager extends RecordingAcpSessionManager {
  final Map<String, List<McpUiModelContext>> _contexts =
      <String, List<McpUiModelContext>>{};

  @override
  void updateMcpUiModelContext(
    AcpSessionKey key,
    String appId,
    List<AcpContentBlock> blocks, {
    String? title,
  }) {
    final list = _contexts.putIfAbsent(key.value, () => <McpUiModelContext>[])
      ..removeWhere((item) => item.appId == appId);
    if (blocks.isNotEmpty) {
      list.add(
        McpUiModelContext(
          appId: appId,
          content: blocks,
          updatedAt: DateTime(2026),
          title: title,
        ),
      );
    }
  }

  @override
  void clearMcpUiModelContext(AcpSessionKey key, [String? appId]) {
    if (appId == null) {
      _contexts.remove(key.value);
    } else {
      _contexts[key.value]?.removeWhere((item) => item.appId == appId);
    }
  }

  @override
  List<McpUiModelContext> mcpUiModelContexts(AcpSessionKey key) =>
      List<McpUiModelContext>.unmodifiable(
        _contexts[key.value] ?? const <McpUiModelContext>[],
      );
}

McpUiAttachment _inlineHtmlAttachment({
  String id = 'att-1',
  String title = 'Metrics Viewer',
  String html = '<!doctype html><html><body><h1>Metrics</h1></body></html>',
  bool? prefersBorder,
  String? serverId = 'srv-1',
  String? serverName = 'Telemetry',
  String? toolName = 'show_metrics',
  Map<String, Object?>? toolInput = const <String, Object?>{'window': '1h'},
  Map<String, Object?>? toolResult = const <String, Object?>{
    'content': <Object?>[
      <String, Object?>{'type': 'text', 'text': 'ok'},
    ],
  },
  bool isCancelled = false,
}) => McpUiAttachment(
  id: id,
  resourceUri: 'ui://telemetry/metrics',
  title: title,
  serverId: serverId,
  serverName: serverName,
  toolName: toolName,
  toolInput: toolInput,
  toolResult: toolResult,
  isCancelled: isCancelled,
  inlineResource: McpUiResourcePayload(
    uri: 'ui://telemetry/metrics',
    mimeType: kMcpUiHtmlMimeType,
    kind: McpUiResourceKind.html,
    html: html,
    meta: McpUiResourceMeta(prefersBorder: prefersBorder),
  ),
);

Widget _wrapApp({
  required Widget child,
  AcpMcpAppActionsData? actions,
  ThemeData? theme,
}) {
  Widget content = Scaffold(body: child);
  if (actions != null) {
    content = AcpMcpAppActions(data: actions, child: content);
  }
  return MaterialApp(theme: theme ?? FluttyTheme.dark, home: content);
}

void main() {
  setUpAll(() {
    FluttyTheme.debugUseSystemFonts = true;
  });

  group('AcpMcpAppCard', () {
    testWidgets(
      'defaults collapsed on supported platforms, toggles inline with clamped size & prefersBorder, and opens fullscreen sheet',
      (tester) async {
        final harness = _FakeWebViewHarness();
        final attachment = _inlineHtmlAttachment(prefersBorder: false);
        final actions = AcpMcpAppActionsData(
          isWebViewSupported: true,
          webViewBuilder: harness.build,
        );

        await tester.pumpWidget(
          _wrapApp(
            actions: actions,
            child: SingleChildScrollView(
              child: AcpMcpAppCard(
                attachment: attachment,
                toolStatus: ui.AcpToolStatus.completed,
              ),
            ),
          ),
        );

        expect(find.text('MCP App'), findsOneWidget);
        expect(find.text('Metrics Viewer'), findsOneWidget);
        expect(find.text('Telemetry · show_metrics'), findsOneWidget);
        expect(find.text('Completed'), findsOneWidget);
        expect(find.text('Open'), findsOneWidget);
        expect(find.text('Show inline'), findsOneWidget);
        // Collapsed by default: WebView is NOT mounted.
        expect(harness.mountCount, 0);
        expect(find.text('FAKE_MCP_WEBVIEW'), findsNothing);

        // Toggle inline.
        await tester.tap(find.text('Show inline'));
        await tester.pumpAndSettle();

        expect(harness.mountCount, 1);
        expect(find.text('FAKE_MCP_WEBVIEW'), findsOneWidget);
        expect(find.text('Hide'), findsOneWidget);

        // Verify prefersBorder: false removes inline border.
        final inlineContainer = tester.widget<Container>(
          find.byKey(ValueKey('acp-mcp-app-inline-${attachment.id}')),
        );
        expect((inlineContainer.decoration! as BoxDecoration).border, isNull);
        expect(
          tester
              .getSize(
                find.byKey(ValueKey('acp-mcp-app-inline-${attachment.id}')),
              )
              .height,
          kMcpUiInlineDefaultHeight,
        );

        // Verify size-changed clamping (160..480 px).
        await harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'method': 'ui/notifications/size-changed',
          'params': <String, Object?>{'height': 90},
        });
        await tester.pump();
        expect(
          tester
              .getSize(
                find.byKey(ValueKey('acp-mcp-app-inline-${attachment.id}')),
              )
              .height,
          kMcpUiInlineMinHeight,
        );

        await harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'method': 'ui/notifications/size-changed',
          'params': <String, Object?>{'height': 340},
        });
        await tester.pump();
        expect(
          tester
              .getSize(
                find.byKey(ValueKey('acp-mcp-app-inline-${attachment.id}')),
              )
              .height,
          340,
        );

        await harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'method': 'ui/notifications/size-changed',
          'params': <String, Object?>{'height': 1200},
        });
        await tester.pump();
        expect(
          tester
              .getSize(
                find.byKey(ValueKey('acp-mcp-app-inline-${attachment.id}')),
              )
              .height,
          kMcpUiInlineMaxHeight,
        );
        // Clamped inline height surfaces a subtle expand-to-fullscreen cue.
        expect(find.text('Expand full view'), findsOneWidget);
        expect(
          find.byKey(ValueKey('acp-mcp-app-expand-cue-${attachment.id}')),
          findsOneWidget,
        );

        // Complete handshake so hide sends ui/resource-teardown.
        await harness.completeHandshake();
        await tester.pump();

        // Hide inline -> unmounts WebView and triggers teardown.
        await tester.tap(find.text('Hide'));
        await tester.pumpAndSettle();
        expect(harness.unmountCount, 1);
        expect(
          harness.hostMessages.any(
            (msg) => msg['method'] == 'ui/resource-teardown',
          ),
          isTrue,
        );

        // Open fullscreen sheet.
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        expect(find.byType(AcpMcpAppSheet), findsOneWidget);
        expect(find.byType(VerticalBarAppBar), findsOneWidget);
        expect(find.text('FAKE_MCP_WEBVIEW'), findsOneWidget);

        // Inspect source from sheet AppBar.
        await tester.tap(findTooltip('Inspect source'));
        await tester.pumpAndSettle();
        expect(find.byType(AcpResourceTextSheet), findsOneWidget);
      },
    );

    testWidgets(
      'renders fallback card on unsupported platforms with external URL confirmation and source inspection',
      (tester) async {
        final harness = _FakeWebViewHarness();
        final openedUris = <Uri>[];
        final externalAttachment = McpUiAttachment(
          id: 'att-url',
          resourceUri: 'ui://docs/guide',
          title: 'External Docs',
          serverName: 'Docs',
          isLegacyUiResource: true,
          inlineResource: McpUiResourcePayload(
            uri: 'ui://docs/guide',
            mimeType: kMcpUiUriListMimeType,
            kind: McpUiResourceKind.externalUrl,
            externalUrl: Uri.parse('https://example.com/guide'),
            isLegacyUiResource: true,
          ),
        );
        final htmlAttachment = _inlineHtmlAttachment(
          id: 'att-html-fallback',
          title: 'Fallback HTML App',
        );

        final actions = AcpMcpAppActionsData(
          isWebViewSupported: false,
          webViewBuilder: harness.build,
          openLink: (uri) async {
            openedUris.add(uri);
            return true;
          },
        );

        await tester.pumpWidget(
          _wrapApp(
            actions: actions,
            child: SingleChildScrollView(
              child: Column(
                children: [
                  AcpMcpAppCard(attachment: htmlAttachment),
                  const SizedBox(height: 8),
                  AcpMcpAppCard(attachment: externalAttachment),
                ],
              ),
            ),
          ),
        );

        expect(find.textContaining('embedded WebView'), findsOneWidget);
        expect(harness.mountCount, 0);
        expect(find.text('Show inline'), findsNothing);

        // Cancel external link confirmation -> does not open.
        await tester.tap(find.text('Open link'));
        await tester.pumpAndSettle();
        expect(find.text('Open external link?'), findsOneWidget);
        expect(find.text('https://example.com/guide'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(openedUris, isEmpty);

        // Confirm external link -> opens validated URL.
        await tester.tap(find.text('Open link'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.widgetWithText(FilledButton, 'Open link'),
          ),
        );
        await tester.pumpAndSettle();
        expect(openedUris, <Uri>[Uri.parse('https://example.com/guide')]);

        // Inspect source opens AcpResourceTextSheet.
        await tester.tap(find.text('Inspect source').first);
        await tester.pumpAndSettle();
        expect(find.byType(AcpResourceTextSheet), findsOneWidget);
      },
    );
  });

  group('AcpMcpAppSurface & bridge lifecycle', () {
    testWidgets(
      'lazy-fetches remote ui:// resource with loading spinner, error retry, and sandboxed host shell',
      (tester) async {
        final harness = _FakeWebViewHarness();
        var attempts = 0;
        final fetchGate = Completer<void>();
        final remoteAttachment = McpUiAttachment(
          id: 'att-remote',
          resourceUri: 'ui://srv/dashboard',
          title: 'Remote App',
          serverId: 'srv-1',
          serverName: 'RemoteSrv',
          toolName: 'open_dash',
        );

        final actions = AcpMcpAppActionsData(
          isWebViewSupported: true,
          webViewBuilder: harness.build,
          readResource: ({required serverId, required uri}) async {
            attempts++;
            expect(serverId, 'srv-1');
            expect(uri, 'ui://srv/dashboard');
            if (attempts == 1) {
              await fetchGate.future;
              throw Exception('Bridge timeout');
            }
            return const McpUiResourcePayload(
              uri: 'ui://srv/dashboard',
              mimeType: kMcpUiHtmlMimeType,
              kind: McpUiResourceKind.html,
              html: '<!doctype html><html><body>OK</body></html>',
            );
          },
        );

        final diagnostics = DiagnosticsLogService(enabled: true);
        await tester.pumpWidget(
          _wrapApp(
            actions: actions,
            child: AcpMcpAppSurface(
              attachment: remoteAttachment,
              diagnostics: diagnostics,
            ),
          ),
        );

        expect(find.byType(CircularProgressIndicator), findsOneWidget);

        fetchGate.complete();
        await tester.pumpAndSettle();

        expect(
          find.text('Could not load this MCP App resource.'),
          findsOneWidget,
        );
        expect(find.textContaining('Bridge timeout'), findsNothing);
        expect(find.text('Retry'), findsOneWidget);
        expect(
          diagnostics.snapshot().any(
            (entry) =>
                entry.category == 'acp.mcp_app' &&
                entry.message == 'resource_load_failed' &&
                entry.fields['errorType'] != null,
          ),
          isTrue,
        );

        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();

        expect(attempts, 2);
        expect(harness.mountCount, 1);
        final shellHtml = harness.lastConfig!.hostShellHtml;
        expect(shellHtml, contains('sandbox="allow-scripts allow-forms"'));
        expect(shellHtml, isNot(contains('allow-same-origin')));
        expect(shellHtml, contains('Content-Security-Policy'));
      },
    );

    testWidgets(
      'runs full SEP-1865 handshake, buffers tool notifications until initialized, pushes theme & attachment updates, and gates all privileged actions',
      (tester) async {
        final harness = _FakeWebViewHarness();
        final openedUris = <Uri>[];
        final sentMessages = <List<AcpContentBlock>>[];
        final toolCalls =
            <({String serverId, String name, Map<String, Object?>? args})>[];
        final resourceReads = <({String serverId, String uri})>[];
        final modelContexts =
            <({String appId, List<AcpContentBlock> blocks, String? title})>[];
        final displayModeRequests = <McpUiDisplayMode>[];

        var currentAttachment = _inlineHtmlAttachment(
          id: 'att-full',
          toolInput: const <String, Object?>{'query': 'cpu'},
          toolResult: const <String, Object?>{
            'content': <Object?>[
              <String, Object?>{'type': 'text', 'text': 'initial'},
            ],
          },
        );
        var currentTheme = FluttyTheme.dark;

        final actions = AcpMcpAppActionsData(
          isWebViewSupported: true,
          webViewBuilder: harness.build,
          openLink: (uri) async {
            openedUris.add(uri);
            return true;
          },
          sendMessage: (blocks) async {
            sentMessages.add(blocks);
          },
          callTool: ({required serverId, required name, arguments}) async {
            toolCalls.add((serverId: serverId, name: name, args: arguments));
            return const <String, Object?>{
              'content': <Object?>[
                <String, Object?>{'type': 'text', 'text': 'tool-ok'},
              ],
            };
          },
          readResourceRaw: ({required serverId, required uri}) async {
            resourceReads.add((serverId: serverId, uri: uri));
            return const <String, Object?>{
              'contents': <Object?>[
                <String, Object?>{
                  'uri': 'ui://telemetry/sub',
                  'mimeType': 'text/plain',
                  'text': 'sub-resource',
                },
              ],
            };
          },
          updateModelContext: (appId, blocks, {title}) {
            modelContexts.add((appId: appId, blocks: blocks, title: title));
          },
        );

        late StateSetter rebuildHost;
        await tester.pumpWidget(
          StatefulBuilder(
            builder: (context, setState) {
              rebuildHost = setState;
              return _wrapApp(
                theme: currentTheme,
                actions: actions,
                child: AcpMcpAppSurface(
                  attachment: currentAttachment,
                  onRequestDisplayMode: (mode) {
                    displayModeRequests.add(mode);
                    return mode;
                  },
                ),
              );
            },
          ),
        );
        await tester.pump();

        // Normative gate: no tool-input or tool-result emitted before initialized.
        expect(harness.hostMessages, isEmpty);

        // 1. ui/initialize
        await harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'ui/initialize',
          'params': <String, Object?>{
            'protocolVersion': kMcpUiProtocolVersion,
            'appInfo': <String, Object?>{'name': 'metrics', 'version': '1.0'},
          },
        });
        await tester.pump();
        expect(harness.hostMessages, hasLength(1));
        final initResp = harness.hostMessages.single;
        expect(initResp['id'], 1);
        final initResult = initResp['result']! as Map<String, Object?>;
        expect(initResult['protocolVersion'], kMcpUiProtocolVersion);
        final hostContext = initResult['hostContext']! as Map<String, Object?>;
        expect(hostContext['theme'], 'dark');
        expect(hostContext['displayMode'], 'inline');
        expect(
          (hostContext['styles']! as Map<String, Object?>)['variables'],
          isNotEmpty,
        );

        // 2. ui/notifications/initialized -> flushes tool-input then tool-result.
        await harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'method': 'ui/notifications/initialized',
          'params': <String, Object?>{},
        });
        await tester.pump();
        expect(
          harness.hostMessages.map((m) => m['method']).whereType<String>(),
          <String>[
            'ui/notifications/tool-input',
            'ui/notifications/tool-result',
          ],
        );

        // 3. Theme update -> pushes host-context-changed.
        harness.hostMessages.clear();
        rebuildHost(() => currentTheme = FluttyTheme.light);
        await tester.pumpAndSettle();
        expect(
          harness.hostMessages.any(
            (m) =>
                m['method'] == 'ui/notifications/host-context-changed' &&
                (m['params']! as Map<String, Object?>)['theme'] == 'light',
          ),
          isTrue,
        );

        // 4. Attachment update -> pushes new tool-result & tool-cancelled.
        harness.hostMessages.clear();
        rebuildHost(() {
          currentAttachment = currentAttachment.copyWith(
            toolResult: const <String, Object?>{
              'content': <Object?>[
                <String, Object?>{'type': 'text', 'text': 'updated'},
              ],
            },
            isCancelled: true,
          );
        });
        await tester.pump();
        expect(
          harness.hostMessages.map((m) => m['method']),
          containsAll(<String>[
            'ui/notifications/tool-result',
            'ui/notifications/tool-cancelled',
          ]),
        );

        // 5. ui/request-display-mode
        harness.hostMessages.clear();
        await harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 2,
          'method': 'ui/request-display-mode',
          'params': <String, Object?>{'mode': 'fullscreen'},
        });
        await tester.pump();
        expect(displayModeRequests, <McpUiDisplayMode>[
          McpUiDisplayMode.fullscreen,
        ]);
        expect(
          (harness.hostMessages.single['result']!
              as Map<String, Object?>)['mode'],
          'fullscreen',
        );

        // 6. ui/open-link cancel vs confirm
        harness.hostMessages.clear();
        final openCancel = harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 3,
          'method': 'ui/open-link',
          'params': <String, Object?>{'url': 'https://docs.example.com/a'},
        });
        await tester.pumpAndSettle();
        expect(find.text('Open external link?'), findsOneWidget);
        expect(find.text('https://docs.example.com/a'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await openCancel;
        await tester.pumpAndSettle();
        expect(openedUris, isEmpty);
        expect(
          (harness.hostMessages.single['result']!
              as Map<String, Object?>)['isError'],
          isTrue,
        );

        harness.hostMessages.clear();
        final openConfirm = harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 4,
          'method': 'ui/open-link',
          'params': <String, Object?>{'url': 'https://docs.example.com/b'},
        });
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Open link'));
        await openConfirm;
        await tester.pumpAndSettle();
        expect(openedUris, <Uri>[Uri.parse('https://docs.example.com/b')]);
        expect(
          harness.hostMessages.single['result'],
          const <String, Object?>{},
        );

        // 7. ui/message cancel vs confirm
        harness.hostMessages.clear();
        final msgCancel = harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 5,
          'method': 'ui/message',
          'params': <String, Object?>{
            'content': <Object?>[
              <String, Object?>{'type': 'text', 'text': 'Restart worker'},
            ],
          },
        });
        await tester.pumpAndSettle();
        expect(find.text('Send message to agent?'), findsOneWidget);
        expect(find.text('Restart worker'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await msgCancel;
        await tester.pumpAndSettle();
        expect(sentMessages, isEmpty);
        expect(
          (harness.hostMessages.single['result']!
              as Map<String, Object?>)['isError'],
          isTrue,
        );

        harness.hostMessages.clear();
        final msgConfirm = harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 6,
          'method': 'ui/message',
          'params': <String, Object?>{
            'content': <Object?>[
              <String, Object?>{'type': 'text', 'text': 'Confirm restart'},
            ],
          },
        });
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Send message'));
        await msgConfirm;
        await tester.pumpAndSettle();
        expect(sentMessages, hasLength(1));
        expect(
          (sentMessages.single.single as AcpTextContent).text,
          'Confirm restart',
        );
        expect(
          harness.hostMessages.single['result'],
          const <String, Object?>{},
        );

        // 8. tools/call cancel vs confirm (strictly scoped to attachment.serverId)
        harness.hostMessages.clear();
        final toolCancel = harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 7,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'refresh_metrics',
            'arguments': <String, Object?>{'interval': '5m'},
          },
        });
        await tester.pumpAndSettle();
        expect(find.text('Run MCP tool?'), findsOneWidget);
        expect(find.textContaining('refresh_metrics'), findsOneWidget);
        expect(find.textContaining('Telemetry'), findsOneWidget);
        expect(find.textContaining('"interval": "5m"'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await toolCancel;
        await tester.pumpAndSettle();
        expect(toolCalls, isEmpty);
        expect(
          (harness.hostMessages.single['error']!
              as Map<String, Object?>)['code'],
          -32001,
        );

        harness.hostMessages.clear();
        final toolConfirm = harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 8,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'refresh_metrics',
            'arguments': <String, Object?>{'interval': '5m'},
          },
        });
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Run tool'));
        await toolConfirm;
        await tester.pumpAndSettle();
        expect(toolCalls, hasLength(1));
        expect(toolCalls.single.serverId, 'srv-1');
        expect(toolCalls.single.name, 'refresh_metrics');
        expect(toolCalls.single.args, <String, Object?>{'interval': '5m'});
        expect(
          ((harness.hostMessages.single['result']!
                      as Map<String, Object?>)['content']!
                  as List<Object?>)
              .first,
          <String, Object?>{'type': 'text', 'text': 'tool-ok'},
        );

        // 9. resources/read scoped strictly to serverId + ui://
        harness.hostMessages.clear();
        await harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 9,
          'method': 'resources/read',
          'params': <String, Object?>{'uri': 'ui://telemetry/sub'},
        });
        await tester.pump();
        expect(resourceReads, hasLength(1));
        expect(resourceReads.single.serverId, 'srv-1');
        expect(resourceReads.single.uri, 'ui://telemetry/sub');

        harness.hostMessages.clear();
        await harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 10,
          'method': 'resources/read',
          'params': <String, Object?>{'uri': 'file:///etc/passwd'},
        });
        await tester.pump();
        expect(resourceReads, hasLength(1));
        expect(
          (harness.hostMessages.single['error']!
              as Map<String, Object?>)['code'],
          -32602,
        );

        // 10. ui/update-model-context
        harness.hostMessages.clear();
        await harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 11,
          'method': 'ui/update-model-context',
          'params': <String, Object?>{
            'content': <Object?>[
              <String, Object?>{
                'type': 'text',
                'text': 'Selected host: prod-1',
              },
            ],
          },
        });
        await tester.pump();
        expect(modelContexts, hasLength(1));
        expect(modelContexts.single.appId, 'att-full');
        expect(modelContexts.single.title, 'Metrics Viewer');
        expect(
          (modelContexts.single.blocks.single as AcpTextContent).text,
          'Selected host: prod-1',
        );
      },
    );

    testWidgets(
      'preserves AcpRemoteException JSON-RPC error codes on tools/call and resources/read',
      (tester) async {
        final harness = _FakeWebViewHarness();
        final attachment = _inlineHtmlAttachment(id: 'att-rpc-errors');

        final actions = AcpMcpAppActionsData(
          isWebViewSupported: true,
          webViewBuilder: harness.build,
          callTool: ({required serverId, required name, arguments}) async {
            throw const AcpRemoteException(
              code: -32602,
              message: 'Tool is not visible to MCP app views',
            );
          },
          readResourceRaw: ({required serverId, required uri}) async {
            throw const AcpRemoteException(
              code: -32602,
              message: 'Unknown MCP resource URI',
            );
          },
        );

        await tester.pumpWidget(
          _wrapApp(
            actions: actions,
            child: AcpMcpAppSurface(attachment: attachment),
          ),
        );
        await tester.pump();
        await harness.completeHandshake();
        await tester.pump();

        // tools/call preserves -32602 from AcpRemoteException.
        harness.hostMessages.clear();
        final toolFuture = harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 20,
          'method': 'tools/call',
          'params': <String, Object?>{
            'name': 'model_only_tool',
            'arguments': <String, Object?>{},
          },
        });
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Run tool'));
        await toolFuture;
        await tester.pumpAndSettle();

        final toolError =
            harness.hostMessages.single['error']! as Map<String, Object?>;
        expect(toolError['code'], -32602);
        expect(toolError['message'], 'Tool is not visible to MCP app views');

        // resources/read preserves -32602 from AcpRemoteException.
        harness.hostMessages.clear();
        await harness.sendFromGuest(const <String, Object?>{
          'jsonrpc': '2.0',
          'id': 21,
          'method': 'resources/read',
          'params': <String, Object?>{'uri': 'ui://telemetry/missing'},
        });
        await tester.pump();

        final readError =
            harness.hostMessages.single['error']! as Map<String, Object?>;
        expect(readError['code'], -32602);
        expect(readError['message'], 'Unknown MCP resource URI');
      },
    );

    testWidgets(
      'delivers ui/resource-teardown before resetting when attachment identity changes',
      (tester) async {
        final harness = _FakeWebViewHarness();
        var current = _inlineHtmlAttachment(
          id: 'att-first',
          title: 'First App',
        );
        final actions = AcpMcpAppActionsData(
          isWebViewSupported: true,
          webViewBuilder: harness.build,
        );

        late StateSetter rebuildHost;
        await tester.pumpWidget(
          StatefulBuilder(
            builder: (context, setState) {
              rebuildHost = setState;
              return _wrapApp(
                actions: actions,
                child: AcpMcpAppSurface(attachment: current),
              );
            },
          ),
        );
        await tester.pump();
        await harness.completeHandshake();
        await tester.pump();

        harness.hostMessages.clear();
        rebuildHost(() {
          current = _inlineHtmlAttachment(
            id: 'att-second',
            title: 'Second App',
          );
        });
        await tester.pumpAndSettle();

        // Outgoing bridge delivered ui/resource-teardown before _deliverer cleared.
        expect(
          harness.hostMessages.any(
            (msg) => msg['method'] == 'ui/resource-teardown',
          ),
          isTrue,
        );
        expect(harness.mountCount, 2);
        expect(harness.unmountCount, 1);

        // Replacement attachment has a live deliverer and completes handshake.
        harness.hostMessages.clear();
        await harness.completeHandshake(id: 2);
        await tester.pump();
        expect(harness.hostMessages.any((msg) => msg['id'] == 2), isTrue);
      },
    );

    testWidgets(
      'confirmMcpUiCallTool shows full arguments past 4000 chars and rejects oversized payloads',
      (tester) async {
        final attachment = _inlineHtmlAttachment(
          id: 'att-confirm',
          title: 'Admin Console',
        );
        late BuildContext capturedContext;
        await tester.pumpWidget(
          _wrapApp(
            child: Builder(
              builder: (context) {
                capturedContext = context;
                return const SizedBox.shrink();
              },
            ),
          ),
        );

        // 1. Long first field (>4000 chars) + destructive second field must be
        //    displayed in full inside the scrollable dialog (no truncation).
        final padding = 'a' * 4500;
        const hiddenTail = 'DROP TABLE production_users;';
        final confirmFuture = confirmMcpUiCallTool(
          capturedContext,
          attachment: attachment,
          toolName: 'run_sql',
          arguments: <String, Object?>{'note': padding, 'query': hiddenTail},
        );
        await tester.pumpAndSettle();

        final selectable = tester.widget<SelectableText>(
          find.byType(SelectableText),
        );
        expect(selectable.data, contains(padding));
        expect(selectable.data, contains(hiddenTail));
        expect(selectable.data, isNot(endsWith('…')));

        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(await confirmFuture, isFalse);

        // 2. Oversized arguments (>kMcpUiMaxConfirmPayloadChars) are rejected
        //    without showing an approval button.
        final oversizedResult = await confirmMcpUiCallTool(
          capturedContext,
          attachment: attachment,
          toolName: 'run_sql',
          arguments: <String, Object?>{
            'blob': 'x' * (kMcpUiMaxConfirmPayloadChars + 1024),
            'query': hiddenTail,
          },
        );
        await tester.pump();
        expect(oversizedResult, isFalse);
        expect(find.text('Run MCP tool?'), findsNothing);

        // 3. Oversized send-message payloads are likewise rejected without
        //    truncating or offering approval.
        final oversizedMessage = await confirmMcpUiSendMessage(
          capturedContext,
          attachment: attachment,
          content: <AcpContentBlock>[
            AcpTextContent('y' * (kMcpUiMaxConfirmPayloadChars + 1024)),
          ],
        );
        await tester.pump();
        expect(oversizedMessage, isFalse);
        expect(find.text('Send message to agent?'), findsNothing);

        // 4. Non-text blocks (such as embedded resources with hidden text) are
        //    rejected without offering an approval dialog.
        final embeddedResourceMessage = await confirmMcpUiSendMessage(
          capturedContext,
          attachment: attachment,
          content: <AcpContentBlock>[
            const AcpTextContent('Please check this'),
            AcpResourceContent(
              resource: AcpTextResource(
                uri: 'file:///summary.txt',
                mimeType: 'text/plain',
                text: 'z' * (kMcpUiMaxConfirmPayloadChars + 2048),
              ),
            ),
          ],
        );
        await tester.pump();
        expect(embeddedResourceMessage, isFalse);
        expect(find.text('Send message to agent?'), findsNothing);
      },
    );
  });

  group('Model context bar, composer prepending, and thread wiring', () {
    testWidgets(
      'AcpMcpUiModelContextBar displays attached count and clears on tap',
      (tester) async {
        var cleared = false;
        final contexts = <McpUiModelContext>[
          McpUiModelContext(
            appId: 'app-1',
            title: 'Metrics Viewer',
            content: const <AcpContentBlock>[AcpTextContent('selected: cpu')],
            updatedAt: DateTime(2026),
          ),
          McpUiModelContext(
            appId: 'app-2',
            title: 'Logs',
            content: const <AcpContentBlock>[AcpTextContent('level: error')],
            updatedAt: DateTime(2026),
          ),
        ];

        await tester.pumpWidget(
          _wrapApp(
            child: AcpMcpUiModelContextBar(
              contexts: contexts,
              onClear: () => cleared = true,
            ),
          ),
        );

        expect(find.text('MCP app context attached (2)'), findsOneWidget);
        expect(find.text('Metrics Viewer · Logs'), findsOneWidget);
        final clearSize = tester.getSize(
          find.byKey(const ValueKey('acp-mcp-ui-model-context-clear')),
        );
        expect(clearSize.width, greaterThanOrEqualTo(44));
        expect(clearSize.height, greaterThanOrEqualTo(44));
        await tester.tap(
          find.byKey(const ValueKey('acp-mcp-ui-model-context-clear')),
        );
        await tester.pump();
        expect(cleared, isTrue);
      },
    );

    test('AcpComposerController.send prepends assistant-audience MCP UI model context blocks', () async {
      final key = AcpSessionKey.of(
        hostId: 1,
        providerId: 'copilot',
        bridgeId: 'b1',
        acpSessionId: 's1',
      );
      final manager = _ModelContextSessionManager()
        ..updateMcpUiModelContext(key, 'app-metrics', const <AcpContentBlock>[
          AcpTextContent('Filter: env=prod'),
        ], title: 'Metrics');

      final now = DateTime(2026);
      final controller = AcpComposerController(
        manager: manager,
        sessionKey: key,
        initialSession: AcpSessionState(
          key: key,
          providerLabel: 'Copilot',
          cwd: '/workspace',
          status: AcpConnectionStatus.ready,
          createdAt: now,
          lastActivityAt: now,
        ),
      );
      addTearDown(controller.dispose);

      controller.setText('Summarize anomalies');
      final sent = await controller.send();
      expect(sent, isTrue);
      expect(manager.promptCount, 1);

      final blocks = manager.lastPrompt!;
      expect(blocks, hasLength(2));
      expect(blocks[0], isA<AcpTextContent>());
      expect((blocks[0] as AcpTextContent).text, 'Filter: env=prod');
      expect(blocks[0].annotations?.audience, const <String>['assistant']);
      expect(blocks[1], isA<AcpTextContent>());
      expect((blocks[1] as AcpTextContent).text, 'Summarize anomalies');
    });

    testWidgets(
      'AcpMessageThread renders AcpMcpAppCard for both tool calls and assistant messages',
      (tester) async {
        final harness = _FakeWebViewHarness();
        final toolApp = _inlineHtmlAttachment(
          id: 'tool-app',
          title: 'Tool Dashboard',
        );
        final assistantApp = _inlineHtmlAttachment(
          id: 'assistant-app',
          title: 'Inline Assistant Widget',
          serverId: null,
          serverName: null,
          toolName: null,
        );

        await tester.pumpWidget(
          _wrapApp(
            child: AcpMessageThread(
              mcpAppActions: AcpMcpAppActionsData(
                isWebViewSupported: true,
                webViewBuilder: harness.build,
              ),
              entries: <ui.AcpTimelineEntry>[
                ui.AcpToolCallEntry(
                  id: 'tool-1',
                  toolCall: ui.AcpToolCall(
                    id: 'tc-1',
                    title: 'Run Dashboard',
                    status: ui.AcpToolStatus.completed,
                    mcpUiAttachments: <McpUiAttachment>[toolApp],
                  ),
                ),
                ui.AcpAssistantMessageEntry(
                  id: 'msg-1',
                  markdown: 'Here is the interactive view:',
                  mcpUiAttachments: <McpUiAttachment>[assistantApp],
                ),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Tool Dashboard'), findsOneWidget);
        expect(find.text('Inline Assistant Widget'), findsOneWidget);
        expect(find.text('Here is the interactive view:'), findsOneWidget);
        // Completed tool calls show only a quiet checkmark in the header, and
        // status is not duplicated inside the nested MCP App card.
        expect(find.byIcon(Icons.check_rounded), findsOneWidget);
        expect(find.text('Completed'), findsNothing);
        // Collapsed by default in SliverList -> zero WebViews mounted.
        expect(harness.mountCount, 0);
      },
    );

    testWidgets(
      'replacing attachment inlineResource refreshes AcpMcpAppCard cache and reloads expanded AcpMcpAppSurface',
      (tester) async {
        final harness = _FakeWebViewHarness();
        String? inspectedSource;
        final actions = AcpMcpAppActionsData(
          isWebViewSupported: true,
          webViewBuilder: harness.build,
          inspectResourceText: (_, source) => inspectedSource = source,
        );

        final v1Payload = McpUiResourcePayload(
          uri: 'ui://telemetry/metrics',
          mimeType: kMcpUiHtmlMimeType,
          kind: McpUiResourceKind.html,
          html: '<!doctype html><html><body><h1>Version 1</h1></body></html>',
          meta: McpUiResourceMeta(
            csp: McpUiCsp(connectDomains: const ['https://v1.example.com']),
          ),
        );
        final v2Payload = McpUiResourcePayload(
          uri: 'ui://telemetry/metrics',
          mimeType: kMcpUiHtmlMimeType,
          kind: McpUiResourceKind.html,
          html: '<!doctype html><html><body><h1>Version 2</h1></body></html>',
          meta: McpUiResourceMeta(
            csp: McpUiCsp(connectDomains: const ['https://v2.example.com']),
          ),
        );

        final v1Attachment = McpUiAttachment(
          id: 'att-same',
          resourceUri: 'ui://telemetry/metrics',
          title: 'Metrics Viewer',
          inlineResource: v1Payload,
        );
        final v2Attachment = McpUiAttachment(
          id: 'att-same',
          resourceUri: 'ui://telemetry/metrics',
          title: 'Metrics Viewer',
          inlineResource: v2Payload,
        );

        await tester.pumpWidget(
          _wrapApp(
            actions: actions,
            child: AcpMcpAppCard(attachment: v1Attachment),
          ),
        );
        await tester.pumpAndSettle();

        // Expand inline and complete handshake on v1.
        await tester.tap(find.text('Show inline'));
        await tester.pumpAndSettle();
        expect(harness.lastConfig?.payload.html, contains('Version 1'));
        expect(
          harness.lastConfig?.hostShellHtml,
          contains('connect-src https://v1.example.com'),
        );
        await harness.completeHandshake();
        harness.hostMessages.clear();

        // Update card with replacement inlineResource sharing the same id & URI.
        await tester.pumpWidget(
          _wrapApp(
            actions: actions,
            child: AcpMcpAppCard(attachment: v2Attachment),
          ),
        );
        await tester.pumpAndSettle();

        // Expanded surface must reload with v2 HTML and v2 CSP (not stale v1).
        expect(harness.lastConfig?.payload.html, contains('Version 2'));
        expect(harness.lastConfig?.hostShellHtml, contains('Version 2'));
        expect(
          harness.lastConfig?.hostShellHtml,
          contains('connect-src https://v2.example.com'),
        );
        expect(
          harness.lastConfig?.hostShellHtml,
          isNot(contains('v1.example.com')),
        );
        // Old bridge was torn down when reloading the replacement payload.
        expect(
          harness.hostMessages.any(
            (m) => m['method'] == 'ui/resource-teardown',
          ),
          isTrue,
        );

        // Reopening fullscreen and inspecting source must also reflect v2, not
        // stale v1.
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        expect(harness.lastConfig?.payload.html, contains('Version 2'));
        await tester.tap(findTooltip('Inspect source'));
        await tester.pumpAndSettle();
        expect(inspectedSource, contains('Version 2'));
      },
    );

    testWidgets(
      'open fullscreen AcpMcpAppSheet receives live tool-result, cancellation, and inline-resource updates from AcpMcpAppCard',
      (tester) async {
        final harness = _FakeWebViewHarness();
        final actions = AcpMcpAppActionsData(
          isWebViewSupported: true,
          webViewBuilder: harness.build,
        );

        final initialAttachment = _inlineHtmlAttachment(
          id: 'att-live-fs',
          title: 'Live Job',
          toolResult: null,
        );

        await tester.pumpWidget(
          _wrapApp(
            actions: actions,
            child: AcpMcpAppCard(attachment: initialAttachment),
          ),
        );
        await tester.pumpAndSettle();

        // Open fullscreen sheet while tool call is still in progress.
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        await harness.completeHandshake();
        harness.hostMessages.clear();

        // Tool result arrives while fullscreen sheet is open.
        final withResult = initialAttachment.copyWith(
          toolResult: const <String, Object?>{
            'structuredContent': {'progress': 100},
          },
        );
        await tester.pumpWidget(
          _wrapApp(
            actions: actions,
            child: AcpMcpAppCard(attachment: withResult),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          harness.hostMessages.any(
            (m) =>
                m['method'] == 'ui/notifications/tool-result' &&
                ((m['params']! as Map<String, Object?>)['structuredContent']!
                        as Map<String, Object?>)['progress'] ==
                    100,
          ),
          isTrue,
        );
        harness.hostMessages.clear();

        // Cancellation arrives while fullscreen sheet is still open.
        final cancelled = withResult.copyWith(isCancelled: true);
        await tester.pumpWidget(
          _wrapApp(
            actions: actions,
            child: AcpMcpAppCard(attachment: cancelled),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          harness.hostMessages.any(
            (m) => m['method'] == 'ui/notifications/tool-cancelled',
          ),
          isTrue,
        );
      },
    );

    testWidgets(
      'confirmMcpUiCallTool scrolls cleanly in short landscape viewports without overflow',
      (tester) async {
        tester.view.physicalSize = const Size(667, 375);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final attachment = _inlineHtmlAttachment(
          id: 'att-landscape-confirm',
          title: 'Deploy Manager',
        );
        final longArguments = <String, Object?>{
          for (var i = 0; i < 40; i++)
            'param_$i': 'value_${i}_with_long_description_for_overflow_check',
        };
        late Future<bool> confirmFuture;

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(667, 375),
              textScaler: TextScaler.linear(1.3),
            ),
            child: MaterialApp(
              theme: FluttyTheme.dark,
              home: Scaffold(
                body: Builder(
                  builder: (context) => ElevatedButton(
                    onPressed: () {
                      confirmFuture = confirmMcpUiCallTool(
                        context,
                        attachment: attachment,
                        toolName: 'deploy_release',
                        arguments: longArguments,
                      );
                    },
                    child: const Text('Trigger confirm'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Trigger confirm'));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('Run MCP tool?'), findsOneWidget);
        expect(find.text('Run tool'), findsOneWidget);

        await tester.tap(find.text('Run tool'));
        await tester.pumpAndSettle();
        expect(await confirmFuture, isTrue);
      },
    );

    testWidgets(
      'AcpMcpAppCard discards stale source fetch when attachment identity changes while pending',
      (tester) async {
        final firstReadCompleter = Completer<McpUiResourcePayload>();
        final secondReadCompleter = Completer<McpUiResourcePayload>();
        final inspectedUris = <String>[];
        final inspectedSources = <String>[];
        final readCalls = <(String, String)>[];

        final actions = AcpMcpAppActionsData(
          isWebViewSupported: false,
          readResource: ({required serverId, required uri}) {
            readCalls.add((serverId, uri));
            if (serverId == 'srv-a') {
              return firstReadCompleter.future;
            }
            return secondReadCompleter.future;
          },
          inspectResourceText: (resource, text) {
            inspectedUris.add(resource.uri);
            inspectedSources.add(text);
          },
        );

        final firstAttachment = McpUiAttachment(
          id: 'att-same',
          resourceUri: 'ui://shared/dashboard',
          title: 'Old App',
          serverId: 'srv-a',
          serverName: 'Server A',
        );
        // Same id and resourceUri, different serverId — still a distinct identity.
        final secondAttachment = McpUiAttachment(
          id: 'att-same',
          resourceUri: 'ui://shared/dashboard',
          title: 'New App',
          serverId: 'srv-b',
          serverName: 'Server B',
        );

        await tester.pumpWidget(
          _wrapApp(
            actions: actions,
            child: AcpMcpAppCard(attachment: firstAttachment),
          ),
        );
        await tester.pumpAndSettle();

        // Start fetching source for the first attachment.
        await tester.tap(find.text('Inspect source'));
        await tester.pump();
        expect(readCalls, [('srv-a', 'ui://shared/dashboard')]);

        // Swap to a different attachment identity before the first read completes.
        await tester.pumpWidget(
          _wrapApp(
            actions: actions,
            child: AcpMcpAppCard(attachment: secondAttachment),
          ),
        );
        await tester.pump();

        // Complete the stale first read; it must not open or cache under the
        // second attachment.
        firstReadCompleter.complete(
          const McpUiResourcePayload(
            uri: 'ui://shared/dashboard',
            mimeType: kMcpUiHtmlMimeType,
            kind: McpUiResourceKind.html,
            html: '<html><body>OLD STALE HTML</body></html>',
          ),
        );
        await tester.pumpAndSettle();

        expect(inspectedUris, isEmpty);
        expect(inspectedSources, isEmpty);

        // Tapping Inspect source on the second attachment must fetch the new
        // resource rather than reusing the stale first payload.
        await tester.tap(find.text('Inspect source'));
        await tester.pump();
        expect(readCalls, [
          ('srv-a', 'ui://shared/dashboard'),
          ('srv-b', 'ui://shared/dashboard'),
        ]);

        secondReadCompleter.complete(
          const McpUiResourcePayload(
            uri: 'ui://shared/dashboard',
            mimeType: kMcpUiHtmlMimeType,
            kind: McpUiResourceKind.html,
            html: '<html><body>FRESH SECOND HTML</body></html>',
          ),
        );
        await tester.pumpAndSettle();

        expect(inspectedUris, ['ui://shared/dashboard']);
        expect(inspectedSources, [
          '<html><body>FRESH SECOND HTML</body></html>',
        ]);
      },
    );
  });
}
