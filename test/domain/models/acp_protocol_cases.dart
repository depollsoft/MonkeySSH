import 'dart:collection';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_authentication.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_mcp_server.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_workspace.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';

class _UnreadableMap extends MapBase<String, Object?> {
  @override
  Iterable<String> get keys => throw StateError('Discarded entry traversed');
  @override
  Object? operator [](Object? key) => throw StateError('Discarded entry read');
  @override
  void operator []=(String key, Object? value) =>
      throw UnsupportedError('read only');
  @override
  void clear() => throw UnsupportedError('read only');
  @override
  Object? remove(Object? key) => throw UnsupportedError('read only');
}

void registerAcpProtocolTests() {
  group('acp_protocol', () {
    test('steering rejects legacy Codex and Claude versions but allows other advertising adapters', () {
      bool supports(
        String? name,
        String? version, {
        Object? steering = const {'supported': true},
        bool inCapabilities = false,
      }) => AcpInitializeResult.fromJson({
        'protocolVersion': 1,
        if (name != null) 'agentInfo': {'name': name, 'version': version},
        if (inCapabilities)
          'agentCapabilities': {
            '_meta': {'steering': steering},
          }
        else if (steering != null)
          '_meta': {'steering': steering},
      }).supportsSteering;

      // Legacy Codex and Claude adapters can start an untracked turn on idle.
      expect(supports('@agentclientprotocol/codex-acp', '2.3.9'), isFalse);
      expect(supports('@agentclientprotocol/codex-acp', '2.4.0-rc.1'), isFalse);
      expect(supports('@agentclientprotocol/codex-acp', '2.4.0'), isTrue);
      expect(supports('@agentclientprotocol/codex-acp', '2.12.1'), isTrue);
      expect(
        supports('@agentclientprotocol/claude-agent-acp', '0.63.9'),
        isFalse,
      );
      expect(
        supports('@agentclientprotocol/claude-agent-acp', '0.64.0-rc.1'),
        isFalse,
      );
      expect(
        supports('@agentclientprotocol/claude-agent-acp', '0.64.0'),
        isTrue,
      );
      expect(supports('@agentclientprotocol/codex-acp', null), isFalse);
      expect(supports('@agentclientprotocol/codex-acp', 'unknown'), isFalse);

      // Other adapters advertising steering are allowed.
      expect(supports('OpenCode', '2.4.4'), isTrue);
      expect(
        supports(
          '@bex-co/muse-code-acp',
          '0.11.0',
          steering: const {
            'supported': true,
            'idle': 'reject',
            'targeting': 'active-at-admission',
          },
        ),
        isTrue,
      );
      expect(supports('custom', '1.0.0'), isTrue);
      expect(supports(null, null), isTrue);
      expect(supports('OpenCode', '2.4.4', steering: true), isTrue);
      expect(supports('OpenCode', '2.4.4', inCapabilities: true), isTrue);

      // Unadvertised or disabled steering stays off.
      expect(
        supports(
          '@agentclientprotocol/codex-acp',
          '2.4.0',
          steering: const {'supported': false},
        ),
        isFalse,
      );
      expect(supports('OpenCode', '2.4.4', steering: null), isFalse);
      expect(supports('OpenCode', '2.4.4', steering: false), isFalse);

      // ACP v2 agents (such as claude-agent-acp v0.115.0+) drop _meta.steering
      // and support native mid-turn steering via concurrent session/prompt.
      final v2Claude = AcpInitializeResult.fromJson({
        'protocolVersion': 2,
        'info': {
          'name': '@agentclientprotocol/claude-agent-acp',
          'version': '0.115.0',
        },
        'capabilities': <String, Object?>{},
      });
      expect(v2Claude.isV2, isTrue);
      expect(v2Claude.supportsSteering, isFalse);
      expect(v2Claude.supportsNativeSteering, isTrue);

      final v1Plain = AcpInitializeResult.fromJson({
        'protocolVersion': 1,
        'agentInfo': {'name': 'Copilot', 'version': '1.0.121'},
        'agentCapabilities': <String, Object?>{},
      });
      expect(v1Plain.isV2, isFalse);
      expect(v1Plain.supportsSteering, isFalse);
      expect(v1Plain.supportsNativeSteering, isFalse);
    });

    test('parses capabilities and preserves unknown extensions', () {
      final result = AcpInitializeResult.fromJson({
        'protocolVersion': 1,
        'agentCapabilities': {
          'loadSession': true,
          'promptCapabilities': {
            'image': true,
            'audio': true,
            'embeddedContext': true,
            'futurePrompt': 1,
          },
          'mcpCapabilities': {'http': true, 'sse': false},
          'sessionCapabilities': {
            'list': true,
            'fork': <String, Object?>{},
            'resume': <String, Object?>{},
            '_future': true,
          },
          '_meta': {'vendor': 'example'},
        },
        'authMethods': [
          {
            'id': 'browser',
            'name': 'Browser login',
            'type': 'agent',
            'futureAuth': true,
          },
        ],
        'futureInitialize': {'enabled': true},
      });

      expect(result.agentCapabilities.loadSession, isTrue);
      expect(result.agentCapabilities.prompt.image, isTrue);
      expect(result.agentCapabilities.prompt.audio, isTrue);
      expect(result.agentCapabilities.prompt.embeddedContext, isTrue);
      expect(result.agentCapabilities.mcp.http, isTrue);
      expect(result.agentCapabilities.session.list, isTrue);
      expect(result.agentCapabilities.session.fork, isTrue);
      expect(result.agentCapabilities.session.resume, isTrue);
      expect(result.agentCapabilities.meta['vendor'], 'example');
      expect(result.agentCapabilities.prompt.extensions['futurePrompt'], 1);
      expect(result.authMethods.single.extensions['futureAuth'], isTrue);
      expect(result.extensions, contains('futureInitialize'));
    });

    test('keeps every sign-in method the pinned adapters advertise', () {
      // Trimmed from each pinned adapter's live initialize response.
      final advertised = <String, List<Map<String, Object?>>>{
        'claude-agent-acp 0.100.0': [
          {
            'id': 'claude-ai-login',
            'name': 'Claude Subscription',
            'type': 'terminal',
            'args': ['--cli', 'auth', 'login', '--claudeai'],
            '_meta': {
              'terminal-auth': {'label': 'Claude Login'},
            },
          },
          {
            'id': 'console-login',
            'name': 'Anthropic Console',
            'type': 'terminal',
            'args': ['--cli', 'auth', 'login', '--console'],
          },
        ],
        // With NO_BROWSER set, as native chat launches it.
        'codex-acp 2.5.0': [
          {
            'id': 'api-key',
            'name': 'API Key',
            '_meta': {
              'api-key': {'provider': 'openai'},
            },
          },
          {'id': 'chat-gpt-device-code', 'name': 'ChatGPT (device code)'},
        ],
        'pi-acp 0.0.34': [
          {
            'id': 'pi_terminal_login',
            'name': 'Launch pi in the terminal',
            'type': 'terminal',
            'args': ['--terminal-login'],
            'env': <String, Object?>{},
          },
        ],
        'muse-code-acp 0.11.0': [
          {
            'id': 'muse-login',
            'name': 'Meta account (browser)',
            'type': 'terminal',
            'args': ['--cli', 'login'],
          },
          {'id': 'meta-api-key', 'name': 'Meta API key'},
        ],
      };
      // Each usable method as its id, type, then arguments.
      final expected = <String, List<List<String>>>{
        'claude-agent-acp 0.100.0': [
          [
            'claude-ai-login',
            'terminal',
            '--cli',
            'auth',
            'login',
            '--claudeai',
          ],
          ['console-login', 'terminal', '--cli', 'auth', 'login', '--console'],
        ],
        'codex-acp 2.5.0': [
          ['api-key', 'agent'],
          ['chat-gpt-device-code', 'agent'],
        ],
        'pi-acp 0.0.34': [
          ['pi_terminal_login', 'terminal', '--terminal-login'],
        ],
        'muse-code-acp 0.11.0': [
          ['muse-login', 'terminal', '--cli', 'login'],
          ['meta-api-key', 'agent'],
        ],
      };
      for (final MapEntry(key: adapter, value: methods) in advertised.entries) {
        final result = AcpInitializeResult.fromJson({
          'protocolVersion': 1,
          'authMethods': methods,
        });
        expect(
          [
            for (final method in usableAcpAuthMethods(result.authMethods))
              [method.id, method.type, ...method.args],
          ],
          expected[adapter],
          reason: adapter,
        );
      }
    });

    test('parses every ACP content shape and unknown content', () {
      final blocks = <AcpContentBlock>[
        AcpContentBlock.fromJson({'type': 'text', 'text': 'hello'}),
        AcpContentBlock.fromJson({
          'type': 'image',
          'data': 'aW1hZ2U=',
          'mimeType': 'image/png',
          'uri': 'file:///image.png',
        }),
        AcpContentBlock.fromJson({
          'type': 'audio',
          'data': 'YXVkaW8=',
          'mimeType': 'audio/wav',
        }),
        AcpContentBlock.fromJson({
          'type': 'resource',
          'resource': {
            'uri': 'file:///notes.txt',
            'text': 'notes',
            'mimeType': 'text/plain',
          },
        }),
        AcpContentBlock.fromJson({
          'type': 'resource_link',
          'name': 'notes.txt',
          'uri': 'file:///notes.txt',
          'size': 5,
        }),
        AcpContentBlock.fromJson({
          'type': 'future_content',
          'payload': {'value': 1},
          '_meta': {'vendor': true},
        }),
      ];

      expect(blocks[0], isA<AcpTextContent>());
      expect(blocks[1], isA<AcpImageContent>());
      expect(blocks[2], isA<AcpAudioContent>());
      expect(blocks[3], isA<AcpResourceContent>());
      expect(blocks[4], isA<AcpResourceLinkContent>());
      final unknown = blocks[5] as AcpUnknownContent;
      expect(unknown.raw['payload'], {'value': 1});
      expect(unknown.meta['vendor'], isTrue);
    });

    test('parses major session update shapes', () {
      final updates = <AcpSessionUpdate>[
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'message-1',
          'content': {'type': 'text', 'text': 'Hello'},
        }),
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'agent_thought_chunk',
          'content': {'type': 'text', 'text': 'Thinking'},
        }),
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'plan',
          'entries': [
            {
              'content': 'Implement',
              'priority': 'high',
              'status': 'in_progress',
            },
          ],
        }),
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'tool_call',
          'toolCallId': 'tool-1',
          'title': 'Edit file',
          'kind': 'edit',
          'status': 'pending',
          'content': [
            {'type': 'text', 'text': 'Preparing'},
            {
              'type': 'diff',
              'path': '/repo/a.dart',
              'oldText': 'a',
              'newText': 'b',
            },
            {'type': 'terminal', 'terminalId': 'terminal-1'},
          ],
          'locations': [
            {'path': '/repo/a.dart', 'line': 3},
          ],
        }),
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'tool-1',
          'status': 'completed',
          'rawOutput': {'count': 1},
        }),
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'available_commands_update',
          'availableCommands': [
            {
              'name': 'review',
              'description': 'Review changes',
              'input': {'hint': 'scope'},
            },
          ],
        }),
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'current_mode_update',
          'currentModeId': 'code',
        }),
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'config_option_update',
          'configOptions': [
            {
              'id': 'model',
              'name': 'Model',
              'category': 'model',
              'type': 'select',
              'currentValue': 'fast',
              'options': [
                {'value': 'fast', 'name': 'Fast'},
              ],
            },
            {
              'id': 'brave',
              'name': 'Brave',
              'type': 'boolean',
              'currentValue': true,
            },
          ],
        }),
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'session_info_update',
          'title': null,
          'updatedAt': '2026-07-11T20:00:00Z',
        }),
        AcpSessionUpdate.fromJson({
          'sessionUpdate': 'usage_update',
          'used': 123,
          'size': 1000,
          'cost': {'amount': 0.2, 'currency': 'USD'},
        }),
        AcpSessionUpdate.fromJson({
          'sessionUpdate': '_vendor_update',
          'newField': 42,
          '_meta': {'vendor': 'example'},
        }),
      ];

      expect(updates[0], isA<AcpContentChunkUpdate>());
      expect(updates[1], isA<AcpContentChunkUpdate>());
      expect(updates[2], isA<AcpPlanUpdate>());
      final toolCall = updates[3] as AcpToolCallUpdate;
      expect(toolCall.isInitial, isTrue);
      expect(toolCall.content, hasLength(3));
      expect(toolCall.content!.first, isA<AcpToolContentBlock>());
      expect(toolCall.content![1], isA<AcpToolDiff>());
      expect(toolCall.content![2], isA<AcpToolTerminal>());
      expect(updates[4], isA<AcpToolCallUpdate>());
      expect(updates[5], isA<AcpAvailableCommandsUpdate>());
      expect(updates[6], isA<AcpCurrentModeUpdate>());
      final config = updates[7] as AcpConfigOptionsUpdate;
      expect(config.options.first, isA<AcpSelectConfigOption>());
      expect(config.options.last, isA<AcpBooleanConfigOption>());
      final info = updates[8] as AcpSessionInfoUpdate;
      expect(info.hasTitle, isTrue);
      expect(info.title, isNull);
      expect(updates[9], isA<AcpUsageUpdate>());
      final unknown = updates[10] as AcpUnknownSessionUpdate;
      expect(unknown.extensions['newField'], 42);
      expect(unknown.meta['vendor'], 'example');
    });

    test('tool update lists skip malformed entries and remain immutable', () {
      final update = AcpToolCallUpdate.fromJson({
        'toolCallId': 'tool-1',
        'content': [
          null,
          1,
          {'type': 'terminal', 'terminalId': 'terminal-1'},
        ],
        'locations': [
          false,
          'bad',
          {'path': '/repo/a.dart', 'line': 3},
        ],
      });
      expect(
        (update.content!.single as AcpToolTerminal).terminalId,
        'terminal-1',
      );
      expect(update.locations!.single.path, '/repo/a.dart');
      expect(() => update.content!.clear(), throwsUnsupportedError);
      expect(() => update.locations!.clear(), throwsUnsupportedError);
      for (final raw in [null, 'bad', 1, <String, Object?>{}]) {
        final partial = AcpToolCallUpdate.fromJson({
          'content': raw,
          'locations': raw,
        });
        expect(partial.content, isNull);
        expect(partial.locations, isNull);
      }
      final omitted = AcpToolCallUpdate.fromJson({});
      expect(omitted.content, isNull);
      expect(omitted.locations, isNull);
      for (final raw in [
        <Object?>[],
        [null, 1],
      ]) {
        final empty = AcpToolCallUpdate.fromJson({
          'content': raw,
          'locations': raw,
        });
        expect(empty.content, isEmpty);
        expect(empty.locations, isEmpty);
      }
    });

    test('permission and configuration lists tolerate malformed entries', () {
      for (final raw in [
        null,
        'bad',
        <Object?>[],
        [null, 1],
      ]) {
        expect(
          AcpPermissionRequest.fromJson({'options': raw}).options,
          isEmpty,
        );
        expect(AcpConfigValueGroup.fromJson({'options': raw}).options, isEmpty);
      }
      final permission = AcpPermissionRequest.fromJson({
        'options': [
          null,
          1,
          {'optionId': 'allow', 'kind': 'allow_once'},
        ],
      });
      final group = AcpConfigValueGroup.fromJson({
        'options': [
          false,
          'bad',
          {'value': 'fast', 'name': 'Fast'},
        ],
      });
      expect(permission.options.single.id, 'allow');
      expect(group.options.single.value, 'fast');
      expect(permission.options.clear, throwsUnsupportedError);
      expect(group.options.clear, throwsUnsupportedError);
    });

    test('normalizes Grok metadata-only reasoning modes', () {
      final result = AcpSessionSetupResult.fromJson({
        'sessionId': 'grok-session',
        '_meta': {
          'x.ai/sessionConfig': {
            'options': [
              {
                'id': 'grok-4.6',
                'category': 'model',
                'label': 'Grok 4.6',
                'selected': true,
              },
              {
                'id': 'high',
                'category': 'mode',
                'label': 'High Effort',
                'description': 'Higher implementation quality',
                'selected': true,
              },
              {
                'id': 'low',
                'category': 'mode',
                'label': 'Low Effort',
                'selected': false,
              },
            ],
          },
        },
      });

      expect(result.modes?.currentModeId, 'high');
      expect(result.modes?.availableModes.map((mode) => mode.id), [
        'high',
        'low',
      ]);
      expect(result.modes?.availableModes.first.name, 'High Effort');
      expect(
        result.modes?.availableModes.first.description,
        contains('quality'),
      );

      final options = AcpSessionOptions.fromJson({
        '_meta': {
          'x.ai/sessionConfig': {
            'options': [
              {
                'id': 'high',
                'category': 'mode',
                'label': 'High Effort',
                'selected': true,
              },
              {
                'id': 'low',
                'category': 'mode',
                'label': 'Low Effort',
                'selected': false,
              },
            ],
          },
        },
      });
      expect(options.modes?.currentModeId, 'high');
      expect(options.modes?.availableModes.map((mode) => mode.id), [
        'high',
        'low',
      ]);
    });

    test('bounds provider plan entry count and content', () {
      final update = AcpSessionUpdate.fromJson({
        'sessionUpdate': 'plan',
        'entries': [
          for (var index = 0; index < acpMaxPlanEntries; index++)
            {
              'content': 'x' * (acpMaxPlanEntryCharacters + 10),
              'priority': 'medium',
              'status': 'pending',
            },
          _UnreadableMap(),
        ],
      }) as AcpPlanUpdate;

      expect(update.entries, hasLength(acpMaxPlanEntries));
      expect(
        update.entries.first.content,
        hasLength(acpMaxPlanEntryCharacters),
      );
    });

    test('parses permissions and forward-compatible stop reasons', () {
      final permission = AcpPermissionRequest.fromJson({
        'sessionId': 'session-1',
        'toolCall': {
          'toolCallId': 'tool-1',
          'title': 'Run tests',
          'kind': 'execute',
        },
        'options': [
          {'optionId': 'yes', 'name': 'Allow', 'kind': 'allow_once'},
        ],
      });
      final prompt = AcpPromptResult.fromJson({
        'stopReason': 'future_stop_reason',
      });

      expect(permission.toolCall.toolCallId, 'tool-1');
      expect(permission.options.single.kind.value, 'allow_once');
      expect(prompt.stopReason.value, 'future_stop_reason');
    });

    test('advertises prompt suggestions and cursors only when enabled', () {
      final none = const AcpClientCapabilities(booleanConfigOptions: false)
          .toJson();
      expect(none.containsKey('session'), isFalse);
      final both = const AcpClientCapabilities(
        booleanConfigOptions: false,
        promptSuggestions: true,
        cursors: true,
      ).toJson();
      expect(both['session'], {
        'promptSuggestions': <String, Object?>{},
        'cursors': <String, Object?>{},
      });
    });

    test('advertises rewind on both protocol versions', () {
      const capabilities = AcpClientCapabilities(
        booleanConfigOptions: false,
        rewind: true,
      );
      const session = {
        'session': {'rewind': <String, Object?>{}},
      };
      expect(
        capabilities.toJson(),
        containsPair('session', session['session']),
      );
      expect(capabilities.toV2Json(), session);
    });

    test('parses prompt suggestions, keeping only text and links', () {
      final update = AcpSessionUpdate.fromJson({
        'sessionUpdate': 'prompt_suggestions_update',
        'suggestions': [
          {
            'prompt': [
              {'type': 'text', 'text': 'Run the '},
              {'type': 'text', 'text': 'tests'},
            ],
          },
          {
            'prompt': [
              {'type': 'image', 'data': 'AA==', 'mimeType': 'image/png'},
            ],
          },
          'not an object',
        ],
      });
      expect(update, isA<AcpPromptSuggestionsUpdate>());
      final suggestions = (update as AcpPromptSuggestionsUpdate).suggestions;
      expect(suggestions, hasLength(1));
      expect(suggestions.single.text, 'Run the tests');
      expect(suggestions.single.prompt, hasLength(2));
    });

    test('parses cursor updates with patch semantics', () {
      final first = AcpSessionUpdate.fromJson({
        'sessionUpdate': 'cursor_update',
        'cursorId': 'c1',
        'anchor': {
          'type': 'user_message',
          'messageId': 'm1',
          'position': 'before',
        },
        'capabilities': {'fork': <String, Object?>{}},
      }) as AcpCursorUpdate;
      expect(first.cursorId, 'c1');
      expect(first.anchor?.type, 'user_message');
      expect(first.anchor?.entityId, 'm1');
      expect(first.anchor?.isAfter, isFalse);
      expect(first.hasCapabilities, isTrue);
      expect(first.canFork, isTrue);

      final untouched = AcpSessionUpdate.fromJson({
        'sessionUpdate': 'cursor_update',
        'cursorId': 'c1',
      }) as AcpCursorUpdate;
      expect(untouched.anchor, isNull);
      expect(untouched.hasCapabilities, isFalse);

      final cleared = AcpSessionUpdate.fromJson({
        'sessionUpdate': 'cursor_update',
        'cursorId': 'c1',
        'capabilities': null,
      }) as AcpCursorUpdate;
      expect(cleared.hasCapabilities, isTrue);
      expect(cleared.canFork, isFalse);

      final tool = AcpSessionUpdate.fromJson({
        'sessionUpdate': 'cursor_update',
        'cursorId': 'c2',
        'anchor': {
          'type': 'tool_call',
          'toolCallId': 't1',
          'position': 'after',
        },
      }) as AcpCursorUpdate;
      expect(tool.anchor?.entityId, 't1');
      expect(tool.anchor?.isAfter, isTrue);
    });

    test('normalizes unknown session and auth status values', () {
      expect(AcpSessionStatus.fromWire('open'), AcpSessionStatus.open);
      expect(AcpSessionStatus.fromWire('evicted'), AcpSessionStatus.saved);
      expect(AcpSessionStatus.fromWire(null), AcpSessionStatus.saved);
      expect(AcpAuthState.fromWire('not_required'), AcpAuthState.notRequired);
      expect(AcpAuthState.fromWire('later'), AcpAuthState.unknown);
    });

    test('detects ACP v2 strictly via info map and parses v2 capabilities', () {
      // Antigravity returns protocolVersion: 2 with v1 agentInfo/agentCapabilities.
      final antigravity = AcpInitializeResult.fromJson({
        'protocolVersion': 2,
        'agentInfo': {'name': 'antigravity', 'version': '1.0.0'},
        'agentCapabilities': {
          'loadSession': true,
          'mcpCapabilities': {'http': true, 'acp': true},
          '_meta': {
            'antigravity': {
              'systemPrompt': {'append': true},
            },
          },
        },
      });
      expect(antigravity.protocolVersion, 2);
      expect(antigravity.isV2, isFalse);
      expect(antigravity.agentInfo?.name, 'antigravity');
      expect(antigravity.agentCapabilities.loadSession, isTrue);
      expect(antigravity.agentCapabilities.mcp.stdio, isTrue);
      expect(antigravity.agentCapabilities.mcp.http, isTrue);
      expect(antigravity.agentCapabilities.mcp.acp, isTrue);

      // True ACP v2 response carries `info` and `capabilities`.
      final v2 = AcpInitializeResult.fromJson({
        'protocolVersion': 2,
        'info': {'name': 'v2-agent', 'title': 'V2 Agent', 'version': '2.0.0'},
        'capabilities': {
          'session': {
            'prompt': {
              'image': <String, Object?>{},
              'audio': <String, Object?>{},
              'embeddedContext': <String, Object?>{},
              'skill': <String, Object?>{},
            },
            'mcp': {
              'stdio': <String, Object?>{},
              'http': <String, Object?>{},
              'acp': <String, Object?>{},
            },
            'delete': <String, Object?>{},
            'additionalDirectories': <String, Object?>{},
            'systemPrompt': {
              'mode': {'override': <String, Object?>{}},
            },
            'fork': <String, Object?>{},
            'archive': <String, Object?>{},
            'status': <String, Object?>{},
            'options': <String, Object?>{},
            'title': <String, Object?>{},
          },
          'auth': {'status': <String, Object?>{}},
          'providers': <String, Object?>{},
        },
        'authMethods': [
          {
            'type': 'terminal',
            'methodId': 'cli-login',
            'name': 'CLI Login',
            'args': ['--login'],
            'env': [
              {'name': 'TOKEN_MODE', 'value': 'device'},
            ],
          },
          {
            'type': 'env_var',
            'id': 'openai-api-key',
            'name': 'OpenAI API Key',
            'vars': [
              {'name': 'OPENAI_API_KEY', 'label': 'API Key'},
              {'name': 'OPENAI_BASE_URL', 'secret': false, 'optional': true},
            ],
            'link': 'https://platform.openai.com/api-keys',
          },
        ],
      });
      expect(v2.isV2, isTrue);
      expect(v2.agentInfo?.name, 'v2-agent');
      expect(v2.agentCapabilities.loadSession, isTrue);
      expect(v2.agentCapabilities.session.list, isTrue);
      expect(v2.agentCapabilities.session.resume, isTrue);
      expect(v2.agentCapabilities.session.close, isTrue);
      expect(v2.agentCapabilities.session.delete, isTrue);
      expect(v2.agentCapabilities.session.additionalDirectories, isTrue);
      expect(v2.agentCapabilities.session.systemPrompt, isTrue);
      expect(v2.agentCapabilities.session.systemPromptOverride, isTrue);
      expect(v2.agentCapabilities.session.fork, isTrue);
      expect(v2.agentCapabilities.session.archive, isTrue);
      expect(v2.agentCapabilities.session.status, isTrue);
      expect(v2.agentCapabilities.session.options, isTrue);
      expect(v2.agentCapabilities.session.title, isTrue);
      expect(v2.agentCapabilities.prompt.image, isTrue);
      expect(v2.agentCapabilities.prompt.audio, isTrue);
      expect(v2.agentCapabilities.prompt.embeddedContext, isTrue);
      expect(v2.agentCapabilities.prompt.skill, isTrue);
      expect(v2.agentCapabilities.mcp.stdio, isTrue);
      expect(v2.agentCapabilities.mcp.http, isTrue);
      expect(v2.agentCapabilities.mcp.acp, isTrue);
      expect(v2.agentCapabilities.auth.logout, isTrue);
      expect(v2.agentCapabilities.auth.status, isTrue);
      expect(v2.agentCapabilities.providers, isTrue);

      final terminalMethod = v2.authMethods.first;
      expect(terminalMethod.id, 'cli-login');
      expect(terminalMethod.isTerminal, isTrue);
      expect(terminalMethod.env, {'TOKEN_MODE': 'device'});

      final envVarMethod = v2.authMethods.last;
      expect(envVarMethod.id, 'openai-api-key');
      expect(envVarMethod.isEnvVar, isTrue);
      expect(envVarMethod.vars, hasLength(2));
      expect(envVarMethod.vars.first.secret, isTrue);
      expect(envVarMethod.vars.first.optional, isFalse);
      expect(envVarMethod.vars.last.secret, isFalse);
      expect(envVarMethod.vars.last.optional, isTrue);
      expect(
        envVarMethod.validatedLink,
        Uri.parse('https://platform.openai.com/api-keys'),
      );

      // v2 without authMethods does not imply auth.logout, and without mcp
      // stdio defaults to false.
      final minimalV2 = AcpInitializeResult.fromJson({
        'protocolVersion': 2,
        'info': {'name': 'min', 'version': '1.0.0'},
        'capabilities': {'session': <String, Object?>{}},
      });
      expect(minimalV2.isV2, isTrue);
      expect(minimalV2.agentCapabilities.loadSession, isTrue);
      expect(minimalV2.agentCapabilities.session.list, isTrue);
      expect(minimalV2.agentCapabilities.mcp.stdio, isFalse);
      expect(minimalV2.agentCapabilities.auth.logout, isFalse);
    });

    test('parses v2 config options, permissions, security warnings, diffs, and token usage', () {
      final config = AcpSessionConfigOption.fromJson({
        'configId': 'model',
        'name': 'Model',
        'type': 'select',
        'currentValue': 'gpt-5',
        'options': [
          {
            'groupId': 'featured',
            'name': 'Featured',
            'options': [
              {'value': 'gpt-5', 'name': 'GPT-5'},
            ],
          },
        ],
      }) as AcpSelectConfigOption;
      expect(config.id, 'model');
      expect(config.groups.single.id, 'featured');

      final longWarning = 'W' * 600;
      final perm = AcpPermissionRequest.fromJson({
        'sessionId': 's1',
        'title': 'Approve shell command',
        'description': 'Runs tests in workspace',
        'subject': {
          'type': 'command',
          'command': 'dart test',
          'cwd': '/repo',
          'toolCallId': 'call_1',
          'terminalId': 'term_1',
        },
        'options': [
          {
            'optionId': 'always',
            'name': 'Always allow',
            'kind': 'allow_always',
            '_meta': {
              'agy.security.warning': {
                'title': 'Broad scope',
                'message': longWarning,
              },
            },
          },
        ],
      });
      expect(perm.isV2, isTrue);
      expect(perm.title, 'Approve shell command');
      expect(perm.description, 'Runs tests in workspace');
      expect(perm.subject, isA<AcpCommandPermissionSubject>());
      final cmdSubject = perm.subject! as AcpCommandPermissionSubject;
      expect(cmdSubject.command, 'dart test');
      expect(cmdSubject.cwd, '/repo');
      expect(cmdSubject.terminalId, 'term_1');
      expect(perm.toolCall.toolCallId, 'call_1');
      final warning = perm.options.single.securityWarning;
      expect(warning, isNotNull);
      expect(warning!.displayText.length, 515);
      expect(warning.displayText, endsWith('...'));

      // v2 tool_call permission preserves inner toolCall title separately from prompt title.
      final toolPerm = AcpPermissionRequest.fromJson({
        'sessionId': 's1',
        'title': 'Prompt copy title',
        'subject': {
          'type': 'tool_call',
          'toolCall': {
            'toolCallId': 'tc_1',
            'title': 'Edit main.dart',
            'kind': 'edit',
          },
        },
        'options': [
          {'optionId': 'allow', 'name': 'Allow', 'kind': 'allow_once'},
        ],
      });
      expect(toolPerm.isV2, isTrue);
      expect(toolPerm.title, 'Prompt copy title');
      expect(toolPerm.toolCall.title, 'Edit main.dart');

      // v2 diff with changes + patch.
      final diff = AcpToolContent.fromJson({
        'type': 'diff',
        'changes': [
          {
            'operation': 'move',
            'oldPath': '/repo/a.dart',
            'path': '/repo/b.dart',
            'fileType': 'text',
          },
        ],
        'patch': {'format': 'git_patch', 'text': '@@ -1 +1 @@\n-old\n+new\n'},
      }) as AcpToolDiff;
      expect(diff.isV2, isTrue);
      expect(diff.path, '/repo/b.dart');
      expect(diff.changes.single.operation, 'move');
      expect(diff.changes.single.oldPath, '/repo/a.dart');
      expect(diff.patch?.format, 'git_patch');

      // AcpMcpServerConfig with ACP transport & v2 stdio encoding.
      final acpServer = AcpMcpServerConfig(
        id: 'local-1',
        name: 'monkeyssh-tools',
        transport: AcpMcpServerTransport.acp,
        serverId: 'monkeyssh:7a72',
      );
      expect(acpServer.toAcpJson(isV2: true), {
        'type': 'acp',
        'name': 'monkeyssh-tools',
        'serverId': 'monkeyssh:7a72',
      });
      expect(AcpMcpServerValidation.server(acpServer), isNull);

      final stdioServer = AcpMcpServerConfig(
        id: 'stdio-1',
        name: 'git',
        transport: AcpMcpServerTransport.stdio,
        command: '/usr/bin/mcp-git',
      );
      expect(stdioServer.toAcpJson().containsKey('type'), isFalse);
      expect(stdioServer.toAcpJson(isV2: true)['type'], 'stdio');

      // AcpClientCapabilities withMetaExtras & toV2Json.
      final caps =
          const AcpClientCapabilities(
            terminalAuth: true,
            elicitationForm: true,
          ).withMetaExtras({
            'github.com/copilot': {
              'events': ['subagent.started'],
            },
          });
      final v2Json = caps.toV2Json();
      expect(v2Json.containsKey('fs'), isFalse);
      expect(v2Json.containsKey('terminal'), isFalse);
      expect(v2Json['auth'], {'terminal': <String, Object?>{}});
      expect(v2Json['_meta'], {
        'github.com/copilot': {
          'events': ['subagent.started'],
        },
      });
    });

    test(
      'parses v2 synchronous prompt response with stopReason as non-async',
      () {
        final syncV2 = AcpPromptResult.fromJson({
          'stopReason': 'end_turn',
          'messageId': 'msg-1',
        }, isV2: true);
        expect(syncV2.isAsyncAck, isFalse);
        expect(syncV2.stopReason, AcpStopReason.endTurn);
        expect(syncV2.messageId, 'msg-1');

        final asyncV2 = AcpPromptResult.fromJson({
          'messageId': 'msg-2',
        }, isV2: true);
        expect(asyncV2.isAsyncAck, isTrue);
        expect(asyncV2.stopReason, AcpStopReason.pending);
        expect(asyncV2.messageId, 'msg-2');

        final emptyAsyncV2 = AcpPromptResult.fromJson(
          const <String, Object?>{},
          isV2: true,
        );
        expect(emptyAsyncV2.isAsyncAck, isTrue);
        expect(emptyAsyncV2.stopReason, AcpStopReason.pending);
      },
    );

    test('env_var validatedLink requires https without userInfo or whitespace/control chars', () {
      Uri? validate(String? link) => AcpAuthMethod(
        id: 'api-key',
        name: 'API Key',
        type: AcpAuthMethod.envVarType,
        link: link,
      ).validatedLink;

      expect(
        validate('https://platform.openai.com/api-keys'),
        Uri.parse('https://platform.openai.com/api-keys'),
      );
      expect(
        validate('  HTTPS://example.com/keys?ref=1  '),
        Uri.parse('HTTPS://example.com/keys?ref=1'),
      );
      expect(validate('http://platform.openai.com/api-keys'), isNull);
      expect(validate('https://user:pass@example.com/keys'), isNull);
      expect(validate('https://user@example.com/keys'), isNull);
      expect(validate('https://example.com/has space'), isNull);
      expect(validate('https://example.com/has\nnewline'), isNull);
      expect(validate('https://example.com/has\u0000nul'), isNull);
      expect(validate('https:///no-host'), isNull);
      expect(validate('javascript:alert(1)'), isNull);
      expect(validate(''), isNull);
      expect(validate(null), isNull);
    });

    test('parses archive and systemPrompt override session capabilities', () {
      final full = AcpSessionCapabilities.fromJson({
        'list': <String, Object?>{},
        'archive': <String, Object?>{},
        'systemPrompt': {
          'mode': {'override': <String, Object?>{}},
        },
        'futureCap': true,
      });
      expect(full.list, isTrue);
      expect(full.archive, isTrue);
      expect(full.systemPrompt, isTrue);
      expect(full.systemPromptOverride, isTrue);
      expect(full.extensions, {'futureCap': true});
      expect(full.toJson(), {
        'list': <String, Object?>{},
        'archive': <String, Object?>{},
        'systemPrompt': {
          'mode': {'override': <String, Object?>{}},
        },
        'futureCap': true,
      });

      final appendOnly = AcpSessionCapabilities.fromJson({
        'archive': true, // Must be a Map capability object, not a bare bool.
        'systemPrompt': <String, Object?>{},
      });
      expect(appendOnly.archive, isFalse);
      expect(appendOnly.systemPrompt, isTrue);
      expect(appendOnly.systemPromptOverride, isFalse);
      expect(appendOnly.toJson(), {'systemPrompt': <String, Object?>{}});

      expect(AcpSessionArchiveFilter.exclude.wireValue, 'exclude');
      expect(AcpSessionArchiveFilter.include.wireValue, 'include');
      expect(AcpSessionArchiveFilter.only.wireValue, 'only');
      expect(AcpSystemPromptMode.append.wireValue, 'append');
      expect(AcpSystemPromptMode.override.wireValue, 'override');
      expect(
        AcpSystemPromptMode.fromWire('override'),
        AcpSystemPromptMode.override,
      );
      expect(AcpSystemPromptMode.fromWire('other'), AcpSystemPromptMode.append);
      expect(AcpSystemPromptMode.fromWire(null), AcpSystemPromptMode.append);
    });

    test('parses AcpSessionInfo.archived with toJson, copyWith, equality', () {
      final parsed = AcpSessionInfo.fromJson(const {
        'sessionId': 's1',
        'cwd': '/repo',
        'title': 'Fix bug',
        'updatedAt': '2026-11-01T10:00:00Z',
        'archived': true,
        'extra': 42,
      });
      expect(parsed.archived, isTrue);
      expect(parsed.extensions, {'extra': 42});
      expect(parsed.toJson(), {
        'sessionId': 's1',
        'cwd': '/repo',
        'title': 'Fix bug',
        'updatedAt': '2026-11-01T10:00:00Z',
        'archived': true,
        'extra': 42,
      });

      final unarchived = parsed.copyWith(archived: false);
      expect(unarchived.archived, isFalse);
      expect(unarchived, isNot(equals(parsed)));
      final cleared = parsed.copyWith(clearArchived: true);
      expect(cleared.archived, isNull);
      expect(cleared.toJson().containsKey('archived'), isFalse);

      final clone = AcpSessionInfo.fromJson(parsed.toJson());
      expect(clone, equals(parsed));
      expect(clone.hashCode, equals(parsed.hashCode));
    });

    test('parses typed AcpInitializeResult.agentInfo without duplicating in '
        'extensions', () {
      final result = AcpInitializeResult.fromJson({
        'protocolVersion': 1,
        'agentInfo': {
          'name': '@agentclientprotocol/codex-acp',
          'title': 'Codex',
          'version': '2.5.0',
        },
        '_meta': {
          'steering': {'supported': true},
        },
      });
      expect(
        result.agentInfo,
        const AcpImplementation(
          name: '@agentclientprotocol/codex-acp',
          title: 'Codex',
          version: '2.5.0',
        ),
      );
      expect(result.extensions.containsKey('agentInfo'), isFalse);
      expect(result.supportsSteering, isTrue);
    });

    test('parses AcpTokenUsage and AcpPromptResult.usage defensively', () {
      final prompt = AcpPromptResult.fromJson({
        'stopReason': 'end_turn',
        'usage': {
          'totalTokens': 53000,
          'inputTokens': 35000,
          'outputTokens': 12000,
          'thoughtTokens': 5000,
          'cachedReadTokens': 4000,
          'cachedWriteTokens': 1000,
          '_meta': {'provider': 'test'},
          'customMetric': 7,
        },
        'extraField': 'kept',
      });
      expect(prompt.stopReason, AcpStopReason.endTurn);
      expect(prompt.extensions, {'extraField': 'kept'});
      expect(
        prompt.usage,
        const AcpTokenUsage(
          totalTokens: 53000,
          inputTokens: 35000,
          outputTokens: 12000,
          thoughtTokens: 5000,
          cachedReadTokens: 4000,
          cachedWriteTokens: 1000,
          meta: {'provider': 'test'},
          extensions: {'customMetric': 7},
        ),
      );
      expect(AcpTokenUsage.tryFromJson(prompt.usage!.toJson()), prompt.usage);

      // Missing required fields or negative values fail softly to null.
      expect(
        AcpTokenUsage.tryFromJson({'totalTokens': 10, 'inputTokens': 5}),
        isNull,
      );
      expect(
        AcpTokenUsage.tryFromJson({
          'totalTokens': -1,
          'inputTokens': 0,
          'outputTokens': 0,
        }),
        isNull,
      );
      expect(AcpTokenUsage.tryFromJson('invalid'), isNull);
      // Negative optional counts are ignored without failing the valid usage.
      final partial = AcpTokenUsage.tryFromJson({
        'totalTokens': 10,
        'inputTokens': 6,
        'outputTokens': 4,
        'thoughtTokens': -5,
      });
      expect(partial, isNotNull);
      expect(partial!.thoughtTokens, isNull);

      // v2 state_update uses the same strict tryFromJson parser.
      final emptyStateUsage = AcpSessionUpdate.fromJson({
        'sessionUpdate': 'state_update',
        'state': 'idle',
        'stopReason': 'end_turn',
        'usage': <String, Object?>{},
      }) as AcpStateUpdate;
      expect(emptyStateUsage.usage, isNull);

      final negativeStateUsage = AcpSessionUpdate.fromJson({
        'sessionUpdate': 'state_update',
        'state': 'idle',
        'usage': {'totalTokens': 10, 'inputTokens': -1, 'outputTokens': 11},
      }) as AcpStateUpdate;
      expect(negativeStateUsage.usage, isNull);

      final validStateUsage = AcpSessionUpdate.fromJson({
        'sessionUpdate': 'state_update',
        'state': 'idle',
        'usage': {'totalTokens': 10, 'inputTokens': 6, 'outputTokens': 4},
      }) as AcpStateUpdate;
      expect(
        validStateUsage.usage,
        const AcpTokenUsage(totalTokens: 10, inputTokens: 6, outputTokens: 4),
      );
    });

    test(
      'parses AcpSessionInfoUpdate.updatedAt and AcpNoticeUpdate extensions',
      () {
        final withTime = AcpSessionUpdate.fromJson({
          'sessionUpdate': 'session_info_update',
          'title': 'Updated',
          'updatedAt': '2026-11-05T12:30:00.000Z',
          'extra': 1,
        }) as AcpSessionInfoUpdate;
        expect(withTime.hasTitle, isTrue);
        expect(withTime.title, 'Updated');
        expect(withTime.hasUpdatedAt, isTrue);
        expect(withTime.updatedAt, DateTime.utc(2026, 11, 5, 12, 30));
        expect(withTime.extensions, {'extra': 1});

        final cleared = AcpSessionUpdate.fromJson({
          'sessionUpdate': 'session_info_update',
          'updatedAt': null,
        }) as AcpSessionInfoUpdate;
        expect(cleared.hasTitle, isFalse);
        expect(cleared.hasUpdatedAt, isTrue);
        expect(cleared.updatedAt, isNull);

        final omitted = AcpSessionUpdate.fromJson({
          'sessionUpdate': 'session_info_update',
        }) as AcpSessionInfoUpdate;
        expect(omitted.hasUpdatedAt, isFalse);
        expect(omitted.updatedAt, isNull);

        final notice = AcpSessionUpdate.fromJson({
          'sessionUpdate': 'notice',
          'title': 'Rate limit',
          'severity': 'warning',
          'description': 'Slow down',
          'retryAfterSeconds': 30,
        }) as AcpNoticeUpdate;
        expect(notice.title, 'Rate limit');
        expect(notice.severity, 'warning');
        expect(notice.description, 'Slow down');
        expect(notice.extensions, {'retryAfterSeconds': 30});
      },
    );

    test('planAcpSessionWorkspaceSetup gates systemPrompt override mode', () {
      const appendOnlyCaps = AcpAgentCapabilities(
        session: AcpSessionCapabilities(systemPrompt: true),
      );
      const overrideCaps = AcpAgentCapabilities(
        session: AcpSessionCapabilities(
          systemPrompt: true,
          systemPromptOverride: true,
        ),
      );
      const noPromptCaps = AcpAgentCapabilities();

      final downgraded = planAcpSessionWorkspaceSetup(
        mcpServers: const [],
        additionalDirectories: const [],
        capabilities: appendOnlyCaps,
        instructions: 'Be concise.',
        systemPromptMode: AcpSystemPromptMode.override,
      );
      expect(downgraded.instructions, 'Be concise.');
      expect(downgraded.systemPromptMode, AcpSystemPromptMode.append);
      expect(downgraded.instructionsUnsupported, isFalse);
      expect(downgraded.instructionsOverrideUnsupported, isTrue);
      expect(downgraded.notice, contains('appended instead'));

      final overridden = planAcpSessionWorkspaceSetup(
        mcpServers: const [],
        additionalDirectories: const [],
        capabilities: overrideCaps,
        instructions: 'Be concise.',
        systemPromptMode: AcpSystemPromptMode.override,
      );
      expect(overridden.instructions, 'Be concise.');
      expect(overridden.systemPromptMode, AcpSystemPromptMode.override);
      expect(overridden.instructionsOverrideUnsupported, isFalse);
      expect(overridden.notice, isNull);

      final unsupported = planAcpSessionWorkspaceSetup(
        mcpServers: const [],
        additionalDirectories: const [],
        capabilities: noPromptCaps,
        instructions: 'Be concise.',
        systemPromptMode: AcpSystemPromptMode.override,
      );
      expect(unsupported.instructions, isNull);
      expect(unsupported.systemPromptMode, AcpSystemPromptMode.append);
      expect(unsupported.instructionsUnsupported, isTrue);
      expect(unsupported.instructionsOverrideUnsupported, isFalse);
    });
  });
}
