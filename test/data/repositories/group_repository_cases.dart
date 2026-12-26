// ignore_for_file: public_member_api_docs

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/group_repository.dart';

void registerGroupRepositoryTests() {
  group('group_repository', () {
    late AppDatabase db;
    late GroupRepository repository;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      repository = GroupRepository(db);
    });

    tearDown(() async {
      await db.close();
    });

    group('GroupRepository', () {
      test('getAll returns empty list initially', () async {
        final groups = await repository.getAll();
        expect(groups, isEmpty);
      });

      test('insert creates a new group', () async {
        final id = await repository.insert(
          GroupsCompanion.insert(name: 'Production'),
        );

        expect(id, greaterThan(0));

        final groups = await repository.getAll();
        expect(groups, hasLength(1));
        expect(groups.first.name, 'Production');
        expect(groups.first.sortOrder, 0);
      });

      test('insert appends groups by sort order', () async {
        await repository.insert(GroupsCompanion.insert(name: 'First'));
        await repository.insert(GroupsCompanion.insert(name: 'Second'));

        final groups = await repository.getAll();
        expect(groups.map((group) => group.sortOrder), [0, 1]);
        expect(groups.map((group) => group.name), ['First', 'Second']);
      });

      test('insert multiple groups', () async {
        await repository.insert(GroupsCompanion.insert(name: 'Group 1'));
        await repository.insert(GroupsCompanion.insert(name: 'Group 2'));
        await repository.insert(GroupsCompanion.insert(name: 'Group 3'));

        final groups = await repository.getAll();
        expect(groups, hasLength(3));
      });
    });
  });
}
