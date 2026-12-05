// ignore_for_file: public_member_api_docs

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';

AcpLaunchCommand _command([List<String> arguments = const ['acp']]) =>
    AcpLaunchCommand(executable: 'goose', arguments: arguments);

AcpCustomProviderDefinition _goose({
  List<String> arguments = const ['acp'],
  List<String> environment = const ['GOOSE_PROVIDER'],
  AcpCustomProviderCwdPolicy cwdPolicy =
      AcpCustomProviderCwdPolicy.chosenDirectory,
}) => AcpCustomProviderDefinition.create(
  id: 'goose',
  label: 'Goose',
  launchCommand: _command(arguments),
  environmentVariableNames: environment,
  cwdPolicy: cwdPolicy,
  now: DateTime.utc(2026),
);

/// Registers tests from acp_custom_provider_test.dart.
void registerDomainModelsAcpCustomProviderTests() {
  group('acp_custom_provider', () {
    group('validators', () {
      test('custom IDs are lowercase slugs outside the built-in namespace', () {
        expect(validateAcpCustomProviderId('  gemini-cli '), 'gemini-cli');
        for (final invalid in [
          '',
          '   ',
          'builtin:goose',
          'Goose',
          'goose agent',
          '-goose',
          'goose\u0000',
          'a' * (acpCustomProviderIdMaxLength + 1),
          // MonkeyMux reads these as built-in agents once `builtin:` is gone.
          'pi-acp',
          'opencode',
          'copilot-cli',
          'any-agent',
        ]) {
          expect(
            () => validateAcpCustomProviderId(invalid),
            throwsFormatException,
            reason: invalid,
          );
        }
      });

      test('labels are trimmed, bounded and free of control characters', () {
        expect(validateAcpProviderLabel('  Goose  '), 'Goose');
        expect(() => validateAcpProviderLabel(' '), throwsFormatException);
        expect(
          () => validateAcpProviderLabel('Go\nose'),
          throwsFormatException,
        );
        expect(
          () => validateAcpProviderLabel('a' * (acpProviderLabelMaxLength + 1)),
          throwsFormatException,
        );
      });

      test('labels fit the bridge limit of 128 UTF-8 bytes', () {
        // 43 characters, but 129 bytes: the bridge would refuse it.
        expect(() => validateAcpProviderLabel('日' * 43), throwsFormatException);
        expect(validateAcpProviderLabel('日' * 42), '日' * 42);
      });

      test('labels and argv reject invisible and reordering characters', () {
        for (final hidden in [
          '\u202E', // right-to-left override
          '\u2066', // left-to-right isolate
          '\u200B', // zero-width space
          '\u2028', // line separator
          '\u0085', // C1 next line
          '\uFEFF', // zero-width no-break space
        ]) {
          expect(
            () => validateAcpProviderLabel('Goose${hidden}x'),
            throwsFormatException,
          );
          expect(
            () => validateAcpLaunchCommand(_command(['acp${hidden}x'])),
            throwsFormatException,
          );
          expect(
            () => validateAcpLaunchCommand(
              AcpLaunchCommand(executable: 'goose${hidden}x'),
            ),
            throwsFormatException,
          );
        }
        // Ordinary punctuation and non-Latin text stay allowed.
        expect(validateAcpProviderLabel(r"Goose's \agent! 日本"), isNotEmpty);
      });

      test('labels and argv reject characters that render as nothing', () {
        for (final blank in [
          '\u3164', // Hangul filler
          '\u115F', // Hangul choseong filler
          '\u2800', // braille pattern blank
          '\u034F', // combining grapheme joiner
          '\uFE0F', // variation selector 16
        ]) {
          final reason = blank.codeUnitAt(0).toRadixString(16);
          expect(
            () => validateAcpProviderLabel('Goose$blank'),
            throwsFormatException,
            reason: reason,
          );
          // The review sheet would show the command without them.
          expect(
            () => validateAcpLaunchCommand(
              AcpLaunchCommand(executable: 'goose$blank'),
            ),
            throwsFormatException,
            reason: reason,
          );
          expect(
            () => validateAcpLaunchCommand(_command(['acp$blank'])),
            throwsFormatException,
            reason: reason,
          );
          expect(
            () => validateAcpLaunchCommand(_command([blank])),
            throwsFormatException,
            reason: reason,
          );
        }
      });

      test('Windows hosts refuse arguments they would not pass exactly', () {
        expect(acpWindowsLaunchArgumentProblem(_command()), isNull);
        for (final argument in [
          '',
          'say "hi"',
          '50%',
          'a&b',
          'a|b',
          'a^b',
          // PowerShell 5.1 quotes it, and the final backslash escapes the quote.
          r'C:\My Dir\',
        ]) {
          expect(
            acpWindowsLaunchArgumentProblem(_command(['acp', argument])),
            isNotNull,
            reason: argument,
          );
        }
        // Without whitespace PowerShell passes it bare, so it is exact.
        expect(
          acpWindowsLaunchArgumentProblem(_command(['acp', r'C:\Dir\'])),
          isNull,
        );
      });

      test('Windows hosts refuse labels the helper would split', () {
        expect(acpWindowsLabelProblem('Goose CLI'), isNull);
        expect(acpWindowsLabelProblem('Goose "dev"'), isNotNull);
        expect(acpWindowsLabelProblem(r'Goose dev\'), isNotNull);
      });

      test('launch commands reject blanks, controls and oversized argv', () {
        expect(
          () => validateAcpLaunchCommand(AcpLaunchCommand(executable: ' ')),
          throwsFormatException,
        );
        expect(
          () =>
              validateAcpLaunchCommand(AcpLaunchCommand(executable: ' goose')),
          throwsFormatException,
        );
        expect(
          () => validateAcpLaunchCommand(_command(const ['ac\u0000p'])),
          throwsFormatException,
        );
        expect(
          () => validateAcpLaunchCommand(
            _command(List.filled(acpLaunchCommandMaxArgumentCount + 1, 'x')),
          ),
          throwsFormatException,
        );
        expect(
          () => validateAcpLaunchCommand(
            _command(['a' * acpLaunchCommandMaxTotalLength]),
          ),
          throwsFormatException,
        );
        expect(() => validateAcpLaunchCommand(_command()), returnsNormally);
      });

      test('environment variable names are normalized identifiers', () {
        expect(
          validateAcpEnvironmentVariableNames([' B_KEY', 'A_KEY', 'B_KEY', '']),
          ['A_KEY', 'B_KEY'],
        );
        for (final invalid in ['1KEY', 'KEY=value', 'MY-KEY', r'$KEY']) {
          expect(
            () => validateAcpEnvironmentVariableNames([invalid]),
            throwsFormatException,
            reason: invalid,
          );
        }
        expect(
          () => validateAcpEnvironmentVariableNames([
            for (var i = 0; i <= acpCustomProviderMaxEnvironmentVariables; i++)
              'KEY_$i',
          ]),
          throwsFormatException,
        );
      });
    });

    group('fingerprint', () {
      test('is a lowercase hex SHA-256 digest', () {
        expect(_goose().fingerprint, matches(RegExp(r'^[0-9a-f]{64}$')));
      });

      test('changes with the label, argv, environment names and cwd '
          'policy', () {
        final base = _goose();
        expect(_goose().fingerprint, base.fingerprint);
        expect(
          _goose(arguments: const ['acp', '--debug']).fingerprint,
          isNot(base.fingerprint),
        );
        expect(
          _goose(arguments: const ['--debug', 'acp']).fingerprint,
          isNot(_goose(arguments: const ['acp', '--debug']).fingerprint),
        );
        expect(
          _goose(environment: const ['OTHER']).fingerprint,
          isNot(base.fingerprint),
        );
        expect(
          _goose(cwdPolicy: AcpCustomProviderCwdPolicy.homeDirectory)
              .fingerprint,
          isNot(base.fingerprint),
        );
        expect(
          base.edit(label: 'Renamed').fingerprint,
          isNot(base.fingerprint),
        );
      });
    });

    group('approval', () {
      test('a new definition is unapproved until approved explicitly', () {
        final created = _goose();
        expect(created.isCommandApproved, isFalse);
        expect(created.approval, isNull);
        final approved = created.approve(now: DateTime.utc(2026, 2));
        expect(approved.isCommandApproved, isTrue);
        expect(approved.approval!.commandFingerprint, created.fingerprint);
        expect(approved.approval!.approvedAt, DateTime.utc(2026, 2));
      });

      test('any change, including a rename, withdraws approval', () {
        final approved = _goose().approve();
        expect(
          approved
              .edit(launchCommand: _command(const ['acp', '--yolo']))
              .isCommandApproved,
          isFalse,
        );
        expect(
          approved.edit(environmentVariableNames: const []).isCommandApproved,
          isFalse,
        );
        expect(
          approved
              .edit(cwdPolicy: AcpCustomProviderCwdPolicy.homeDirectory)
              .isCommandApproved,
          isFalse,
        );
        expect(approved.edit(label: 'Goose CLI').isCommandApproved, isFalse);
        expect(approved.edit().isCommandApproved, isTrue);
      });

      test('a stored approval for another fingerprint does not authorize', () {
        final approved = _goose().approve();
        final tampered = AcpCustomProviderDefinition.tryFromJson({
          ...approved.toJson(),
          'command': ['goose', 'acp', '--extra'],
        });
        expect(tampered, isNotNull);
        expect(tampered!.isCommandApproved, isFalse);
      });
    });

    group('storage JSON', () {
      test('round-trips including approval', () {
        final approved = _goose().approve(now: DateTime.utc(2026, 3));
        final decoded = AcpCustomProviderDefinition.tryFromJson(
          jsonDecode(jsonEncode(approved.toJson())),
        );
        expect(decoded, approved);
        expect(decoded!.isCommandApproved, isTrue);
      });

      test('rejects malformed entries instead of throwing', () {
        final valid = _goose().toJson();
        for (final invalid in <Object?>[
          null,
          'goose',
          {...valid, 'id': 'builtin:goose'},
          {...valid, 'command': <String>[]},
          {...valid, 'command': 'goose acp'},
          {
            ...valid,
            'environmentVariables': {'KEY': 'secret'},
          },
          {...valid, 'workingDirectory': 'elsewhere'},
          {...valid, 'createdAt': 'yesterday'},
          {...valid, 'approval': 'yes'},
        ]) {
          expect(
            AcpCustomProviderDefinition.tryFromJson(invalid),
            isNull,
            reason: '$invalid',
          );
        }
      });

      test('a stored ID that became reserved moves instead of vanishing', () {
        // Saved before `opencode` was reserved, for example by an older build.
        final approved = _goose().approve();
        final stored = [
          {...approved.toJson(), 'id': 'opencode', 'label': 'OpenCode'},
          {...approved.toJson(), 'id': 'custom-opencode', 'label': 'Mine'},
        ];

        final decoded = decodeStoredAcpCustomProviders(stored);

        expect(decoded.map((definition) => definition.id), [
          'custom-opencode-2',
          'custom-opencode',
        ]);
        final moved = decoded.first;
        expect(moved.label, 'OpenCode');
        expect(moved.launchCommand, approved.launchCommand);
        expect(moved.renamedFromId, 'opencode');
        expect(moved.isCommandApproved, isFalse);
        // The note survives a save until the user approves the new ID.
        final saved = AcpCustomProviderDefinition.tryFromJson(moved.toJson())!;
        expect(saved.id, 'custom-opencode-2');
        expect(saved.renamedFromId, 'opencode');
        expect(saved.approve().renamedFromId, isNull);
        // New definitions and imports still refuse the reserved ID.
        expect(
          () => decodeAcpCustomProviderImport(
            jsonEncode({...approved.toExportJson(), 'id': 'opencode'}),
          ),
          throwsFormatException,
        );
      });

      group('decodeMigratedAcpCustomProviders', () {
        final goose = _goose();
        Map<String, Object?> stored(String id, String label) => {
          ...goose.toJson(),
          'id': id,
          'label': label,
        };

        test('moves an imported reserved ID past the local IDs', () {
          final decoded = decodeMigratedAcpCustomProviders(
            local: [stored('custom-opencode', 'Mine')],
            imported: [stored('opencode', 'OpenCode')],
          );
          expect(decoded.imported.single.id, 'custom-opencode-2');
          final merged = mergeImportedAcpCustomProviders(
            local: decoded.local,
            imported: decoded.imported,
            keepUnmatchedLocal: true,
          );
          expect(merged.map((definition) => definition.label), [
            'Mine',
            'OpenCode',
          ]);
        });

        test('moves a local reserved ID past the imported IDs', () {
          final decoded = decodeMigratedAcpCustomProviders(
            local: [stored('opencode', 'OpenCode')],
            imported: [stored('custom-opencode', 'Theirs')],
          );
          expect(decoded.local.single.id, 'custom-opencode-2');
          final merged = mergeImportedAcpCustomProviders(
            local: decoded.local,
            imported: decoded.imported,
            keepUnmatchedLocal: true,
          );
          expect(merged.map((definition) => definition.label), [
            'OpenCode',
            'Theirs',
          ]);
        });

        test('matches the moved copy of the same agent', () {
          final local = decodeStoredAcpCustomProviders([
            stored('opencode', 'OpenCode'),
          ]);
          expect(local.single.id, 'custom-opencode');
          final decoded = decodeMigratedAcpCustomProviders(
            local: [for (final definition in local) definition.toJson()],
            imported: [stored('opencode', 'OpenCode (newer)')],
          );
          expect(decoded.imported.single.id, 'custom-opencode');
          final merged = mergeImportedAcpCustomProviders(
            local: decoded.local,
            imported: decoded.imported,
            keepUnmatchedLocal: true,
          );
          expect(merged.single.label, 'OpenCode (newer)');
        });

        test('keeps every entry on both sides', () {
          final many = [
            for (var i = 0; i <= acpCustomProviderMaxCount; i++)
              stored('agent-$i', 'Agent $i'),
          ];
          final decoded = decodeMigratedAcpCustomProviders(
            local: many,
            imported: many,
          );
          expect(decoded.local, hasLength(acpCustomProviderMaxCount + 1));
          expect(decoded.imported, hasLength(acpCustomProviderMaxCount + 1));
        });
      });

      test('decodeStoredAcpCustomProviders can keep every entry', () {
        final many = [
          for (var i = 0; i <= acpCustomProviderMaxCount; i++)
            {..._goose().toJson(), 'id': 'agent-$i'},
        ];
        expect(
          decodeStoredAcpCustomProviders(many),
          hasLength(acpCustomProviderMaxCount),
        );
        expect(
          decodeStoredAcpCustomProviders(many, limit: null),
          hasLength(acpCustomProviderMaxCount + 1),
        );
      });

      test('decodeStoredAcpCustomProviders skips bad and repeated entries', () {
        final goose = _goose();
        final decoded = decodeStoredAcpCustomProviders([
          goose.toJson(),
          {'id': 'broken'},
          goose.toJson(),
        ]);
        expect(decoded, [goose]);
      });

      test('toString never includes the label or command', () {
        final rendered = AcpCustomProviderDefinition.create(
          id: 'secret-agent',
          label: 'Secret label',
          launchCommand: AcpLaunchCommand(
            executable: '/opt/secret/bin',
            arguments: const ['--token-file', '/tmp/x'],
          ),
        ).toString();
        expect(rendered, isNot(contains('secret')));
        expect(rendered, isNot(contains('Secret')));
        expect(rendered, isNot(contains('token')));
      });
    });

    group('export and import', () {
      test('exports carry names only, never approvals or values', () {
        final approved = _goose().approve();
        final text = encodeAcpCustomProviderExport([approved]);
        final document = jsonDecode(text) as Map<String, Object?>;
        expect(document['format'], acpCustomProviderExportFormat);
        expect(document['version'], acpCustomProviderExportVersion);
        final agent = (document['agents']! as List).single as Map;
        expect(agent, {
          'id': 'goose',
          'label': 'Goose',
          'command': ['goose', 'acp'],
          'environmentVariables': ['GOOSE_PROVIDER'],
          'workingDirectory': 'chosen',
        });
        expect(text, isNot(contains('approval')));
        expect(text, isNot(contains('commandFingerprint')));
        expect(text, isNot(contains(approved.fingerprint)));
      });

      test('imports arrive unapproved even when they claim approval', () {
        final approved = _goose().approve();
        final forged = {
          'format': acpCustomProviderExportFormat,
          'version': 1,
          'agents': [approved.toJson()],
        };
        final imported = decodeAcpCustomProviderImport(jsonEncode(forged));
        expect(imported.single.id, 'goose');
        expect(imported.single.approval, isNull);
        expect(imported.single.isCommandApproved, isFalse);
      });

      test('accepts a bare list or a single agent object', () {
        final agent = _goose().toExportJson();
        expect(
          decodeAcpCustomProviderImport(jsonEncode([agent])),
          hasLength(1),
        );
        expect(decodeAcpCustomProviderImport(jsonEncode(agent)), hasLength(1));
      });

      test('rejects literal environment values with a clear message', () {
        final agent = {
          ..._goose().toExportJson(),
          'environmentVariables': {'OPENAI_API_KEY': 'sk-secret'},
        };
        expect(
          () => decodeAcpCustomProviderImport(jsonEncode(agent)),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'message',
              contains('by name only'),
            ),
          ),
        );
      });

      test('rejects invalid documents with user-facing messages', () {
        for (final text in [
          'not json',
          '[]',
          '{"format": "something-else", "agents": []}',
          '{"format": "$acpCustomProviderExportFormat", "version": 99, "agents": []}',
          jsonEncode([_goose().toExportJson(), _goose().toExportJson()]),
          jsonEncode({'id': 'x', 'label': 'X'}),
        ]) {
          expect(
            () => decodeAcpCustomProviderImport(text),
            throwsFormatException,
            reason: text,
          );
        }
      });
    });

    group('mergeImportedAcpCustomProviders', () {
      final approvedLocal = _goose().approve();
      final other = AcpCustomProviderDefinition.create(
        id: 'kimi',
        label: 'Kimi',
        launchCommand: AcpLaunchCommand(
          executable: 'kimi',
          arguments: const ['acp'],
        ),
      ).approve();

      test('keeps approval only for an identical, locally approved launch', () {
        final sameImport = decodeAcpCustomProviderImport(
          encodeAcpCustomProviderExport([approvedLocal]),
        );
        final merged = mergeImportedAcpCustomProviders(
          local: [approvedLocal],
          imported: sameImport,
          keepUnmatchedLocal: true,
        );
        expect(merged.single.isCommandApproved, isTrue);
      });

      test('a relabelled import of an approved agent goes back to review', () {
        // Same id and argv as the approved agent, with a hostile label.
        final relabelled = decodeAcpCustomProviderImport(
          encodeAcpCustomProviderExport([
            approvedLocal.edit(label: r"Goose\'; touch /tmp/pwned; #"),
          ]),
        );
        final merged = mergeImportedAcpCustomProviders(
          local: [approvedLocal],
          imported: relabelled,
          keepUnmatchedLocal: true,
        );
        expect(merged.single.label, r"Goose\'; touch /tmp/pwned; #");
        expect(merged.single.isCommandApproved, isFalse);
      });

      test('never drops agents past the limit; callers reject the count', () {
        final many = [
          for (var i = 0; i <= acpCustomProviderMaxCount; i++)
            AcpCustomProviderDefinition.create(
              id: 'agent-$i',
              label: 'Agent $i',
              launchCommand: AcpLaunchCommand(executable: 'agent'),
            ),
        ];
        expect(
          mergeImportedAcpCustomProviders(
            local: const [],
            imported: many,
            keepUnmatchedLocal: false,
          ),
          hasLength(acpCustomProviderMaxCount + 1),
        );
      });

      test('a changed import replaces the local one unapproved', () {
        final changed = decodeAcpCustomProviderImport(
          encodeAcpCustomProviderExport([
            approvedLocal.edit(launchCommand: _command(const ['acp', '--x'])),
          ]),
        );
        final merged = mergeImportedAcpCustomProviders(
          local: [approvedLocal, other],
          imported: changed,
          keepUnmatchedLocal: true,
        );
        expect(merged.map((definition) => definition.id), ['goose', 'kimi']);
        expect(merged.first.isCommandApproved, isFalse);
        expect(merged.last.isCommandApproved, isTrue);
      });

      test('drops forged approvals and unmatched local entries on replace', () {
        final forged = AcpCustomProviderDefinition.tryFromJson({
          ...approvedLocal.toJson(),
          'id': 'forged',
        })!;
        expect(forged.isCommandApproved, isTrue);
        final merged = mergeImportedAcpCustomProviders(
          local: [other],
          imported: [forged],
          keepUnmatchedLocal: false,
        );
        expect(merged.single.id, 'forged');
        expect(merged.single.isCommandApproved, isFalse);
      });
    });

    test('built-in providers are not custom', () {
      for (final provider in acpBuiltinProviders) {
        expect(provider.isCustom, isFalse);
      }
      expect(_goose().isCustom, isTrue);
    });
  });
}
