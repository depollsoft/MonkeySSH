import 'dart:convert';
import 'dart:ui' show SemanticsAction;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/a2ui.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/mcp_ui.dart';
import 'package:monkeyssh/presentation/widgets/acp_mcp_app_actions.dart';
import 'package:monkeyssh/presentation/widgets/acp_mcp_app_card.dart';

const _layout = [
  {
    'version': '1.0',
    'createSurface': {
      'surfaceId': 'report',
      'catalogId': a2uiBasicCatalog,
      'components': [
        {
          'id': 'root',
          'component': 'Column',
          'children': [
            'title',
            'summary',
            'rule',
            'period',
            'branch',
            'include',
            'send',
          ],
        },
        {
          'id': 'title',
          'component': 'Text',
          'variant': 'h2',
          'text': {'@path': '/title'},
        },
        {
          'id': 'summary',
          'component': 'Text',
          'text': 'Choose a time range and branch for the build report.',
        },
        {'id': 'rule', 'component': 'Divider'},
        {
          'id': 'period',
          'component': 'ChoicePicker',
          'label': 'Time range',
          'variant': 'mutuallyExclusive',
          'options': [
            {'label': '24 hours', 'value': 'day'},
            {'label': '7 days', 'value': 'week'},
            {'label': '30 days', 'value': 'month'},
          ],
          'value': {'@path': '/period'},
        },
        {
          'id': 'branch',
          'component': 'TextField',
          'label': 'Branch',
          'value': {'@path': '/branch'},
        },
        {
          'id': 'include',
          'component': 'CheckBox',
          'label': 'Include skipped jobs',
          'value': {'@path': '/include'},
        },
        {
          'id': 'send',
          'component': 'Button',
          'variant': 'primary',
          'child': 'button-label',
          'action': {
            'event': {
              'name': 'create_report',
              'context': {
                'period': {'@path': '/period'},
                'branch': {'@path': '/branch'},
                'includeSkipped': {'@path': '/include'},
              },
            },
          },
        },
        {'id': 'button-label', 'component': 'Text', 'text': 'Create report'},
      ],
    },
  },
];
const _data = {
  'title': 'Build activity',
  'branch': 'main',
  'include': false,
  'period': ['week'],
  'private': 'excluded',
};
const _messages = [
  ..._layout,
  {
    'version': '1.0',
    'updateDataModel': {'surfaceId': 'report', 'value': _data},
  },
];
const _reply = {
  'content': [
    {'type': 'text', 'text': 'Report ready.'},
  ],
  '_meta': {
    kA2uiExtensionId: {
      'messages': [
        {
          'version': '1.0',
          'updateComponents': {
            'surfaceId': 'report',
            'components': [
              {
                'id': 'root',
                'component': 'Column',
                'children': ['title', 'stats', 'caption'],
              },
              {
                'id': 'stats',
                'component': 'Row',
                'children': ['passed', 'failed'],
              },
              {'id': 'passed', 'component': 'Card', 'child': 'pass-count'},
              {'id': 'failed', 'component': 'Card', 'child': 'fail-count'},
              {
                'id': 'pass-count',
                'component': 'Text',
                'text': '42 passed',
                'variant': 'h3',
              },
              {
                'id': 'fail-count',
                'component': 'Text',
                'text': '2 failed',
                'variant': 'h3',
              },
              {
                'id': 'caption',
                'component': 'Text',
                'text': 'Both failures came from the Windows build.',
                'variant': 'caption',
              },
            ],
          },
        },
        {
          'version': '1.0',
          'updateDataModel': {
            'surfaceId': 'report',
            'path': '/title',
            'value': '44 builds completed',
          },
        },
      ],
    },
  },
};

McpUiAttachment _view({bool linked = false}) => attachmentFromMcpUiToolEvent(
  McpUiToolEvent(
    eventId: 'e1',
    serverId: 'srv',
    serverName: 'Build monitor',
    toolName: 'build_report',
    phase: McpUiToolEventPhase.result,
    timestampMs: 1,
    resourceUri: linked ? 'a2ui://build/report' : null,
    result: linked
        ? const {'structuredContent': _data}
        : const {
            '_meta': {
              kA2uiExtensionId: {'messages': _messages},
            },
          },
  ),
)!;

Widget _app(McpUiAttachment attachment, AcpMcpAppActionsData actions) =>
    MaterialApp(
      theme: FluttyTheme.light,
      home: Scaffold(
        body: SingleChildScrollView(
          child: AcpMcpAppCard(attachment: attachment, actions: actions),
        ),
      ),
    );

void main() {
  setUpAll(() {
    FluttyTheme.debugUseSystemFonts = true;
  });

  testWidgets(
    'icon buttons announce the bound label or action and retain their tap',
    (tester) async {
      for (final useLabel in [false, true]) {
        final button = {
          'id': 'root',
          'component': 'Button',
          'child': 'icon',
          if (useLabel)
            '@accessibility': {
              'label': {'@path': '/description'},
            },
          'action': {
            'event': {'name': 'refresh'},
          },
        };
        final create = {
          'version': '1.0',
          'createSurface': {
            'surfaceId': 'icons',
            'catalogId': a2uiBasicCatalog,
            'dataModel': {'description': 'Refresh builds'},
            'components': [
              button,
              {'id': 'icon', 'component': 'Icon', 'name': 'check'},
            ],
          },
        };
        final view = _view().copyWith(
          toolResult: {
            '_meta': {
              kA2uiExtensionId: {
                'messages': [create],
              },
            },
          },
        );
        await tester.pumpWidget(
          _app(
            view,
            AcpMcpAppActionsData(
              callTool: ({required serverId, required name, arguments}) async =>
                  {},
            ),
          ),
        );
        final node = tester.getSemantics(find.byType(FilledButton));
        expect(node.label, useLabel ? 'Refresh builds' : 'refresh');
        expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      }
    },
  );

  testWidgets('discrete sliders snap edits to the declared interval', (
    tester,
  ) async {
    final payload = _view().copyWith(
      toolResult: const {
        '_meta': {
          kA2uiExtensionId: {
            'messages': [
              {
                'version': '1.0',
                'createSurface': {
                  'surfaceId': 'test',
                  'catalogId': a2uiBasicCatalog,
                  'dataModel': {'level': 0},
                  'components': [
                    {
                      'id': 'root',
                      'component': 'Slider',
                      'label': 'Level',
                      'min': 0,
                      'max': 100,
                      'steps': 5,
                      'value': {'@path': '/level'},
                    },
                  ],
                },
              },
            ],
          },
        },
      },
    );
    await tester.pumpWidget(
      _app(
        payload,
        AcpMcpAppActionsData(
          callTool: ({required serverId, required name, arguments}) async => {},
        ),
      ),
    );
    final slider = find.byType(Slider);
    expect(tester.widget<Slider>(slider).divisions, 5);
    await tester.tapAt(tester.getCenter(slider) + const Offset(40, 0));
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(slider).value, 60);
  });

  testWidgets('narrow layouts wrap choices and expose the disclosure state', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(_app(_view(), const AcpMcpAppActionsData()));
    expect(find.text('Read only'), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).readOnly, isTrue);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byIcon(Icons.expand_less));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.byIcon(Icons.expand_more));
    await tester.pumpAndSettle();
    expect(find.text('Build activity'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'two mounted fields reflect one binding without moving focus or the caret',
    (tester) async {
      final view = _view().copyWith(
        toolResult: const {
          '_meta': {
            kA2uiExtensionId: {
              'messages': [
                {
                  'version': '1.0',
                  'createSurface': {
                    'surfaceId': 's',
                    'catalogId': a2uiBasicCatalog,
                    'dataModel': {'branch': 'main'},
                    'components': [
                      {
                        'id': 'root',
                        'component': 'Column',
                        'children': ['left', 'right'],
                      },
                      {
                        'id': 'left',
                        'component': 'TextField',
                        'label': 'Source',
                        'value': {'@path': '/branch'},
                      },
                      {
                        'id': 'right',
                        'component': 'TextField',
                        'label': 'Mirror',
                        'value': {'@path': '/branch'},
                      },
                    ],
                  },
                },
              ],
            },
          },
        },
      );
      await tester.pumpWidget(
        _app(
          view,
          AcpMcpAppActionsData(
            callTool: ({required serverId, required name, arguments}) async =>
                {},
          ),
        ),
      );
      final fields = find.byType(EditableText);
      await tester.showKeyboard(fields.first);
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'release',
          selection: TextSelection.collapsed(offset: 3),
        ),
      );
      await tester.pump();
      final left = tester.widget<EditableText>(fields.first);
      final right = tester.widget<EditableText>(fields.last);
      expect(left.focusNode.hasFocus, isTrue);
      expect(left.controller.selection.baseOffset, 3);
      expect(right.controller.text, 'release');
      await tester.enterText(fields.last, 'dev');
      await tester.pump();
      expect(left.controller.text, 'dev');
      expect(right.focusNode.hasFocus, isTrue);
    },
  );

  testWidgets(
    'an MCP A2UI event binds edits and applies the approved action reply',
    (tester) async {
      tester.view.physicalSize = const Size(390, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final calls = <Map<String, Object?>>[];
      final actions = AcpMcpAppActionsData(
        isWebViewSupported: false,
        callTool: ({required serverId, required name, arguments}) async {
          expect(serverId, 'srv');
          expect(name, 'a2ui_action');
          calls.add(arguments!);
          return _reply;
        },
      );
      await tester.pumpWidget(_app(_view(), actions));
      expect(find.text('Build activity'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'dev');
      await tester.tap(find.text('24 hours'));
      await tester.tap(find.byType(Checkbox));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Create report'));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('Send action?'), findsOneWidget);
      expect(
        find.text('build_report requests “create_report”.'),
        findsOneWidget,
      );
      expect(calls, isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
      await tester.tap(find.text('Create report'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.text('Send action'));
      await tester.pumpAndSettle();
      final args = calls.single;
      expect(args['name'], 'create_report');
      expect(args['surfaceId'], 'report');
      expect(args['sourceComponentId'], 'send');
      expect(args['context'], {
        'branch': 'dev',
        'period': ['day'],
        'includeSkipped': true,
      });
      expect(find.text('44 builds completed'), findsOneWidget);
      expect(find.text('42 passed'), findsOneWidget);
      expect(find.text('Create report'), findsNothing);
    },
  );

  testWidgets(
    'linked templates load on demand from the owner, including read-only chats',
    (tester) async {
      var reads = 0;
      final actions = AcpMcpAppActionsData(
        readResource: ({required serverId, required uri}) async {
          expect(serverId, 'srv');
          expect(uri, 'a2ui://build/report');
          reads++;
          return McpUiResourcePayload.tryFromResourceObject({
            'uri': uri,
            'mimeType': kA2uiMimeType,
            'text': jsonEncode(_layout),
          })!;
        },
      );
      await tester.pumpWidget(_app(_view(linked: true), actions.readOnly));
      expect(reads, 0);
      await tester.tap(find.text('Load view'));
      await tester.pumpAndSettle();
      expect(reads, 1);
      expect(find.text('Build activity'), findsOneWidget);
      expect(find.text('Read only'), findsOneWidget);
      expect(
        tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
        isNull,
      );
    },
  );

  testWidgets(
    'inline ACP resources render natively without a proxy or WebView',
    (tester) async {
      final attachments = extractMcpUiAttachmentsFromContentBlocks([
        AcpResourceContent(
          resource: AcpTextResource(
            uri: 'a2ui://preview',
            mimeType: 'application/a2ui+json; charset=utf-8',
            text: jsonEncode(_messages),
          ),
        ),
      ], ownerId: 'm');
      expect(attachments.single.isA2ui, isTrue);
      await tester.pumpWidget(
        _app(
          attachments.single,
          const AcpMcpAppActionsData(isWebViewSupported: false),
        ),
      );
      expect(find.text('Build activity'), findsOneWidget);
      expect(find.text('Read only'), findsOneWidget);
      expect(find.text('Open'), findsNothing);
    },
  );

  testWidgets(
    'cyclic graph and malformed updates degrade without running content',
    (tester) async {
      for (final raw in [
        'invalid',
        jsonEncode([
          {
            'version': '1.0',
            'createSurface': {
              'surfaceId': 's',
              'catalogId': a2uiBasicCatalog,
              'components': [
                {'id': 'root', 'component': 'Card', 'child': 'root'},
              ],
            },
          },
        ]),
      ]) {
        final inline = McpUiResourcePayload.tryFromResourceObject({
          'uri': 'a2ui://preview',
          'mimeType': kA2uiMimeType,
          'text': raw,
        })!;
        await tester.pumpWidget(
          _app(
            McpUiAttachment(
              id: 's',
              resourceUri: inline.uri,
              title: 'Preview',
              inlineResource: inline,
            ),
            const AcpMcpAppActionsData(),
          ),
        );
        expect(find.textContaining('unsupported layout'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    },
  );
}
