// ignore_for_file: public_member_api_docs

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/presentation/widgets/acp_choice_list.dart';
import 'package:monkeyssh/presentation/widgets/acp_config_option_controls.dart';

import '../support/fake_acp_session_manager.dart';

Future<void> _pump(
  WidgetTester tester,
  Widget child, {
  Size size = const Size(400, 800),
  bool wrapInMaterialApp = true,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    wrapInMaterialApp ? MaterialApp(home: Scaffold(body: child)) : child,
  );
}

void registerAcpConfigOptionControlsTests() {
  group('acp_config_option_controls', () {
    testWidgets(
      'renders select + boolean and applies changes via generic setter',
      (tester) async {
        final calls = <(String, Object)>[];
        await _pump(
          tester,
          AcpConfigOptionControls(
            options: const [
              AcpSelectConfigOption(
                id: 'model',
                name: 'Model',
                category: 'model',
                currentValue: 'fast',
                options: [
                  AcpConfigValue(value: 'fast', name: 'Fast'),
                  AcpConfigValue(value: 'smart', name: 'Smart'),
                ],
              ),
              AcpBooleanConfigOption(
                id: 'yolo',
                name: 'Auto-approve',
                category: 'permissions',
                currentValue: false,
              ),
            ],
            onSetConfigOption: (id, value) async => calls.add((id, value)),
          ),
        );

        expect(find.widgetWithText(ListTile, 'Model'), findsOneWidget);
        expect(find.text('Auto-approve'), findsOneWidget);

        // Toggle the boolean.
        await tester.tap(find.byType(Switch));
        await tester.pumpAndSettle();
        expect(calls, contains(('yolo', true)));

        // Change the select via the value picker.
        await tester.tap(find.widgetWithText(ListTile, 'Model'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Smart'));
        await tester.pumpAndSettle();
        expect(calls, contains(('model', 'smart')));
      },
    );

    testWidgets('says which setting waits for the running turn to end', (
      tester,
    ) async {
      const model = AcpSelectConfigOption(
        id: 'model',
        name: 'Model',
        category: 'model',
        currentValue: 'smart',
        options: [AcpConfigValue(value: 'smart', name: 'Smart')],
      );
      const effort = AcpSelectConfigOption(
        id: 'effort',
        name: 'Effort',
        category: 'thought_level',
        currentValue: 'high',
        options: [AcpConfigValue(value: 'high', name: 'High')],
      );
      await _pump(
        tester,
        AcpConfigOptionControls(
          options: const [model, effort],
          onSetConfigOption: (_, _) async {},
          deferredOptionIds: const {'model'},
        ),
      );

      const note = 'Applies after the current turn';
      expect(
        find.descendant(
          of: find.widgetWithText(ListTile, 'Model'),
          matching: find.text(note),
        ),
        findsOneWidget,
      );
      expect(find.text(note), findsOneWidget);
    });

    for (final width in [400.0, 800.0]) {
      testWidgets('settings route stays live at width $width', (tester) async {
        AcpSessionManagerState state({required bool value}) =>
            AcpSessionManagerState(
              sessions: [
                fakeAcpSession(
                  configOptions: [
                    AcpBooleanConfigOption(
                      id: 'flag',
                      name: 'Flag',
                      currentValue: value,
                    ),
                  ],
                ),
              ],
            );
        final manager = FakeAcpSessionManager(
          sessions: state(value: false).sessions,
        );
        addTearDown(manager.dispose);
        await _pump(
          tester,
          ProviderScope(
            overrides: [acpSessionManagerProvider.overrideWithValue(manager)],
            child: MaterialApp(
              home: Builder(
                builder: (context) => TextButton(
                  onPressed: () =>
                      showAcpConfigOptions(context, sessionKey: fakeAcpKey()),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
          size: Size(width, 800),
          wrapInMaterialApp: false,
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);

        for (final value in [true, false]) {
          await tester.tap(find.byType(Switch));
          await tester.pumpAndSettle();
          expect(manager.configOptionSets.last, ('flag', value));
          manager.emit(state(value: value));
          await tester.pumpAndSettle();
          expect(tester.widget<Switch>(find.byType(Switch)).value, value);
        }
        expect(manager.configOptionSets, [('flag', true), ('flag', false)]);

        manager.emit(state(value: true));
        await tester.pumpAndSettle();
        expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
      });
    }

    testWidgets(
      'falls back to legacy mode only when no generic option exists',
      (tester) async {
        final modeCalls = <String>[];
        await _pump(
          tester,
          AcpConfigOptionControls(
            options: const [],
            onSetConfigOption: (_, _) async {},
            modeState: const AcpSessionModeState(
              currentModeId: 'ask',
              availableModes: [
                AcpSessionMode(id: 'ask', name: 'Ask'),
                AcpSessionMode(id: 'auto', name: 'Auto'),
              ],
            ),
            onSetMode: (modeId) async => modeCalls.add(modeId),
          ),
        );

        expect(find.widgetWithText(ListTile, 'Mode'), findsOneWidget);
        await tester.tap(find.widgetWithText(ListTile, 'Mode'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Auto'));
        await tester.pumpAndSettle();
        expect(modeCalls, ['auto']);
      },
    );

    testWidgets('surfaces an error when a setter fails', (tester) async {
      await _pump(
        tester,
        AcpConfigOptionControls(
          options: const [
            AcpBooleanConfigOption(
              id: 'flag',
              name: 'Flag',
              currentValue: false,
            ),
          ],
          onSetConfigOption: (_, _) async => throw StateError('nope'),
        ),
      );

      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();
      expect(find.text('Could not apply this setting.'), findsOneWidget);
    });

    testWidgets('disables controls when not enabled', (tester) async {
      await _pump(
        tester,
        AcpConfigOptionControls(
          options: const [
            AcpBooleanConfigOption(
              id: 'flag',
              name: 'Flag',
              currentValue: true,
            ),
          ],
          onSetConfigOption: (_, _) async {},
          enabled: false,
        ),
      );

      final switchWidget = tester.widget<Switch>(find.byType(Switch));
      expect(switchWidget.onChanged, isNull);
    });

    testWidgets('renders unknown option types as a disabled row', (
      tester,
    ) async {
      await _pump(
        tester,
        AcpConfigOptionControls(
          options: const [
            AcpUnknownConfigOption(
              id: 'future',
              name: 'Future Setting',
              type: 'slider',
              raw: {},
            ),
          ],
          onSetConfigOption: (_, _) async {},
        ),
      );
      expect(find.text('Unsupported setting'), findsOneWidget);
    });

    testWidgets('dismissing the value picker applies no change', (
      tester,
    ) async {
      final calls = <(String, Object)>[];
      await _pump(
        tester,
        AcpConfigOptionControls(
          options: const [
            AcpSelectConfigOption(
              id: 'model',
              name: 'Model',
              category: 'model',
              currentValue: 'fast',
              options: [
                AcpConfigValue(value: 'fast', name: 'Fast'),
                AcpConfigValue(value: 'smart', name: 'Smart'),
              ],
            ),
          ],
          onSetConfigOption: (id, value) async => calls.add((id, value)),
        ),
      );

      await tester.tap(find.widgetWithText(ListTile, 'Model'));
      await tester.pumpAndSettle();
      // Dismiss the value sheet without choosing (tap the scrim).
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'orders and labels standard v1 categories and formats unknown categories',
      (tester) async {
        await _pump(
          tester,
          AcpConfigOptionControls(
            options: const [
              AcpBooleanConfigOption(
                id: 'perm',
                name: 'Auto-approve',
                category: 'permission',
                currentValue: false,
              ),
              AcpSelectConfigOption(
                id: 'mode',
                name: 'Session mode',
                category: 'mode',
                currentValue: 'code',
                options: [AcpConfigValue(value: 'code', name: 'Code')],
              ),
              AcpSelectConfigOption(
                id: 'thinking',
                name: 'Thinking level',
                category: 'thought_level',
                currentValue: 'high',
                options: [AcpConfigValue(value: 'high', name: 'High')],
              ),
              AcpBooleanConfigOption(
                id: 'fast',
                name: 'Fast mode',
                category: 'speed',
                currentValue: true,
              ),
              AcpSelectConfigOption(
                id: 'ctx',
                name: 'Context window',
                category: 'model_config',
                currentValue: '200k',
                options: [AcpConfigValue(value: '200k', name: '200k')],
              ),
              AcpSelectConfigOption(
                id: 'model',
                name: 'Primary model',
                category: 'model',
                currentValue: 'opus',
                options: [AcpConfigValue(value: 'opus', name: 'Opus')],
              ),
              AcpBooleanConfigOption(
                id: 'custom',
                name: 'Verbose trace',
                category: '_custom_trace',
                currentValue: false,
              ),
              AcpBooleanConfigOption(
                id: 'blank',
                name: 'Uncategorized',
                category: '   ',
                currentValue: false,
              ),
            ],
            onSetConfigOption: (_, _) async {},
          ),
          size: const Size(400, 1400),
        );

        final orderedHeadings = [
          'Model',
          'Model settings',
          'Speed',
          'Thinking',
          'Mode',
          'Permissions',
          'Custom trace',
          'Other',
        ];
        for (final heading in orderedHeadings) {
          expect(
            find.text(heading),
            findsOneWidget,
            reason: 'expected heading "$heading"',
          );
        }
        expect(find.text('Thought_level'), findsNothing);
        expect(find.text('Model_config'), findsNothing);
        expect(find.text('_custom_trace'), findsNothing);

        final tops = [
          for (final heading in orderedHeadings)
            tester.getTopLeft(find.text(heading)).dy,
        ];
        for (var i = 1; i < tops.length; i++) {
          expect(
            tops[i],
            greaterThan(tops[i - 1]),
            reason:
                '${orderedHeadings[i]} should appear below ${orderedHeadings[i - 1]}',
          );
        }
      },
    );

    testWidgets(
      'groups provider-prefixed legacy models under section headers in '
      'settings and picker',
      (tester) async {
        final modelCalls = <String>[];
        await _pump(
          tester,
          AcpConfigOptionControls(
            options: const [],
            onSetConfigOption: (_, _) async {},
            modelState: const AcpModelState(
              currentModelId: 'openai-codex:gpt-6.2-codex',
              availableModels: [
                AcpModelInfo(
                  id: 'openai-codex:gpt-6.2-codex',
                  name: 'ChatGPT or Codex Subscription · gpt-6.2-codex',
                  description:
                      'Provider: ChatGPT or Codex Subscription • current',
                ),
                AcpModelInfo(
                  id: 'openai-codex:gpt-6.2-codex-mini',
                  name: 'ChatGPT or Codex Subscription · gpt-6.2-codex-mini',
                  description: 'Provider: ChatGPT or Codex Subscription',
                ),
              ],
            ),
            onSetModel: (modelId) async => modelCalls.add(modelId),
          ),
        );

        // Summary tile shows model name and provider group on separate lines.
        expect(find.text('gpt-6.2-codex'), findsOneWidget);
        expect(find.text('ChatGPT or Codex Subscription'), findsOneWidget);

        await tester.tap(find.widgetWithText(ListTile, 'Model'));
        await tester.pumpAndSettle();

        // Bottom sheet displays the provider once as a header with clean
        // radio items underneath.
        expect(find.text('gpt-6.2-codex-mini'), findsOneWidget);
        expect(
          find.text('ChatGPT or Codex Subscription · gpt-6.2-codex-mini'),
          findsNothing,
        );
        await tester.tap(find.text('gpt-6.2-codex-mini'));
        await tester.pumpAndSettle();
        expect(modelCalls, ['openai-codex:gpt-6.2-codex-mini']);
      },
    );

    Future<List<Object>> openModelSetting(
      WidgetTester tester, {
      String current = '0',
    }) async {
      final selected = <Object>[];
      await _pump(
        tester,
        AcpConfigOptionControls(
          options: [
            AcpSelectConfigOption(
              id: 'model',
              name: 'Model',
              category: 'model',
              currentValue: current,
              options: [
                for (var i = 0; i < 100; i++)
                  AcpConfigValue(value: '$i', name: 'Variant $i'),
              ],
            ),
          ],
          onSetConfigOption: (id, value) async => selected.add(value),
        ),
      );
      await tester.tap(find.widgetWithText(ListTile, 'Model'));
      await tester.pumpAndSettle();
      return selected;
    }

    testWidgets(
      'large model setting builds only nearby options and can select the last',
      (tester) async {
        final selected = await openModelSetting(tester);
        expect(find.text('Variant 1'), findsOneWidget);
        expect(find.text('Variant 99', skipOffstage: false), findsNothing);
        final state = Scrollable.of(tester.element(find.text('Variant 1')));
        await tester.scrollUntilVisible(
          find.text('Variant 99'),
          520,
          scrollable: find.byElementPredicate((e) => e == state.context),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Variant 99'));
        await tester.pump();
        expect(find.text('Variant 50', skipOffstage: false), findsNothing);
        await tester.pumpAndSettle();
        expect(selected, ['99']);
      },
    );

    testWidgets(
      'large model setting tabs to the current radio and wraps past the last',
      (tester) async {
        final selected = await openModelSetting(tester, current: '99');
        expect(find.text('Variant 50', skipOffstage: false), findsNothing);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(
          find
              .widgetWithText(RadioListTile<String>, 'Variant 99')
              .hitTestable(),
          findsOneWidget,
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        expect(selected, ['0']);
      },
    );

    testWidgets(
      'large model setting can wrap to the last radio from the first',
      (tester) async {
        final selected = await openModelSetting(tester);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pumpAndSettle();
        expect(selected, ['99']);
      },
    );

    testWidgets(
      'large model setting keeps all radios for accessible navigation',
      (tester) async {
        tester.binding.platformDispatcher.accessibilityFeaturesTestValue =
            const FakeAccessibilityFeatures(accessibleNavigation: true);
        addTearDown(
          tester.binding.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );
        await openModelSetting(tester);
        expect(
          find.byType(RadioListTile<String>, skipOffstage: false),
          findsNWidgets(100),
        );
      },
    );

    testWidgets('large model lists skip dividers in the announced order', (
      tester,
    ) async {
      await _pump(
        tester,
        const AcpChoiceList(
          selectedRadio: '2',
          rows: [
            Text('First'),
            Divider(),
            RadioListTile<String>(value: '2', title: Text('Selected')),
            Divider(),
            Text('Last'),
          ],
        ),
      );
      final list = find.byType(CustomScrollView);
      expect(tester.widget<CustomScrollView>(list).semanticChildCount, 3);
      expect(
        tester
            .widgetList<IndexedSemantics>(
              find.descendant(
                of: list,
                matching: find.byType(IndexedSemantics),
              ),
            )
            .map((row) => row.index),
        [0, 1, 2],
      );
    });

    testWidgets('collapses large multi-group select pickers consistently', (
      tester,
    ) async {
      final calls = <(String, Object)>[];
      AcpConfigValueGroup group(String id, String name) => AcpConfigValueGroup(
        id: id,
        name: name,
        options: [
          for (var i = 1; i <= (id == 'anthropic' ? 100 : 7); i++)
            AcpConfigValue(value: '$id/m$i', name: '$name model $i'),
        ],
      );
      await _pump(
        tester,
        AcpConfigOptionControls(
          options: [
            AcpSelectConfigOption(
              id: 'model',
              name: 'Model',
              category: 'model',
              currentValue: 'openai/m2',
              groups: [
                group('openai', 'ChatGPT or Codex Subscription'),
                group('anthropic', 'Anthropic'),
              ],
            ),
          ],
          onSetConfigOption: (id, value) async => calls.add((id, value)),
        ),
      );

      await tester.tap(find.widgetWithText(ListTile, 'Model'));
      await tester.pumpAndSettle();

      // Active group opens by default; the other stays collapsed behind its
      // count row.
      final semantics = tester.ensureSemantics();
      try {
        expect(
          find.text('ChatGPT or Codex Subscription model 7'),
          findsOneWidget,
        );
        expect(find.text('Anthropic'), findsOneWidget);
        expect(find.text('Anthropic model 1'), findsNothing);
        expect(
          tester.getSemantics(
            find.byKey(
              const ValueKey('acp-config-group-ChatGPT or Codex Subscription'),
            ),
          ),
          isSemantics(hasExpandedState: true, isExpanded: true),
        );
        expect(
          tester.getSemantics(
            find.byKey(const ValueKey('acp-config-group-Anthropic')),
          ),
          isSemantics(hasExpandedState: true, isExpanded: false),
        );

        await tester.tap(
          find.byKey(const ValueKey('acp-config-group-Anthropic')),
        );
        await tester.pumpAndSettle();
        expect(
          find.text('ChatGPT or Codex Subscription model 7'),
          findsNothing,
        );
        expect(find.text('Anthropic model 3'), findsOneWidget);
        expect(
          tester.getSemantics(
            find.byKey(const ValueKey('acp-config-group-Anthropic')),
          ),
          isSemantics(hasExpandedState: true, isExpanded: true),
        );

        expect(
          find.text('Anthropic model 100', skipOffstage: false),
          findsNothing,
        );
        // Collapsing and reopening the same group changes the list layout.
        final header = find.text('Anthropic');
        Focus.of(tester.element(header)).requestFocus();
        await tester.pumpAndSettle();
        for (final open in [false, true]) {
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();
          expect(
            find.text('Anthropic model 3'),
            open ? findsOneWidget : findsNothing,
          );
          expect(Focus.of(tester.element(header)).hasFocus, isTrue);
        }
        expect(
          find.text('Anthropic model 100', skipOffstage: false),
          findsOneWidget,
        );
        await tester.tap(find.text('Anthropic model 3'));
        await tester.pumpAndSettle();
        expect(calls, [('model', 'anthropic/m3')]);
      } finally {
        semantics.dispose();
      }
    });
  });
}
