import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/native.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/remote_archive_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/screens/remote_text_editor_screen.dart';
import 'package:monkeyssh/presentation/screens/sftp_browser_view.dart';
import 'package:monkeyssh/presentation/screens/sftp_screen.dart';

import '../../helpers/in_memory_sftp.dart';
import '../../helpers/test_fixtures.dart';
import '../../helpers/tooltip_finder.dart';

const _home = '/home/demo';
const _phone = Size(411, 780);
const _phoneOnItsSide = Size(780, 411);

String _fileName(int i) => 'report-${'$i'.padLeft(6, '0')}.txt';
String _folderName(int i) => 'batch-${'$i'.padLeft(6, '0')}';

/// A host that takes a moment to list a folder, as every real one does.
class _Host extends InMemorySftpClient {
  @override
  Future<List<SftpName>> listdir(String path) async {
    final names = await super.listdir(path);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    return names;
  }
}

/// A home folder with [folders] folders and [files] files.
_Host _host({
  int folders = 5,
  int files = 0,
  Iterable<String> more = const [],
}) {
  final server = _Host();
  for (var i = 0; i < folders; i++) {
    server.directories.add('$_home/${_folderName(i)}');
  }
  for (final name in [for (var i = 0; i < files; i++) _fileName(i), ...more]) {
    server.writeFile('$_home/$name', utf8.encode('text\n'));
  }
  return server;
}

void _resize(WidgetTester tester, Size size, {double textScale = 1}) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
}

Future<void> _open(
  WidgetTester tester,
  InMemorySftpClient server, {
  Size size = _phone,
  double textScale = 1,
  String? path,
  RemoteFilePickerConstraints? constraints,
  bool showHidden = true,
  RemoteCommandRunner? runner,
  ThemeData? theme,
  bool settle = true,
}) async {
  _resize(tester, size, textScale: textScale);
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearAllTestValues);
  final ssh = ClosableMockSshClient();
  when(ssh.sftp).thenAnswer((_) async => server);
  final session = SshSession(
    connectionId: 7,
    hostId: 1,
    client: ssh,
    config: const SshConnectionConfig(
      hostname: 'demo.example.com',
      port: 22,
      username: 'demo',
    ),
  );
  addTearDown(session.close);
  final store = MemorySftpBrowserViewStore();
  await store.save(1, SftpBrowserViewSettings(showHidden: showHidden));
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  addTearDown(db.close);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(db),
        activeSessionsProvider.overrideWith(
          () => TestActiveSessionsNotifier(sessions: [session]),
        ),
        monetizationServiceProvider.overrideWithValue(
          createMockMonetizationService(),
        ),
        monetizationStateProvider.overrideWith(
          (ref) => Stream.value(freeMonetizationState),
        ),
        sftpBrowserViewStoreProvider.overrideWithValue(store),
        if (runner != null)
          remoteCommandRunnerFactoryProvider.overrideWithValue((_) => runner),
      ],
      child: MaterialApp(
        theme: theme ?? FluttyTheme.dark,
        home: SftpScreen(
          hostId: 1,
          connectionId: 7,
          initialPath: path,
          selectionConstraints: constraints,
        ),
      ),
    ),
  );
  if (settle) await tester.pumpAndSettle();
}

/// The browser saves its filter a moment after the last change.
Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 1));
}

final _list = find.descendant(
  of: find.byType(RefreshIndicator),
  matching: find.byType(Scrollable),
);

ScrollPosition _position(WidgetTester tester) =>
    tester.state<ScrollableState>(_list).position;

String _nameOf(ListTile row) {
  final title = row.title! as Text;
  return title.data ?? title.textSpan!.toPlainText();
}

/// The rows on screen, top to bottom.
List<({String name, Rect rect})> _rows(WidgetTester tester) => [
  for (final element
      in find.descendant(of: _list, matching: find.byType(ListTile)).evaluate())
    if (tester.getRect(find.byElementPredicate((e) => e == element))
        case final rect when rect.overlaps(tester.getRect(_list)))
      (name: _nameOf(element.widget as ListTile), rect: rect),
]..sort((a, b) => a.rect.top.compareTo(b.rect.top));

/// Which row the top of the list cuts, and how far down that row.
(String, double) _top(WidgetTester tester) {
  final (:name, :rect) = _rows(tester).first;
  return (name, (tester.getRect(_list).top - rect.top) / rect.height);
}

Future<void> _scrollTo(WidgetTester tester, double offset) async {
  _position(tester).jumpTo(offset);
  await tester.pump();
}

Future<int> _rowsBuiltDuring(Future<void> Function() action) async {
  var rows = 0;
  debugOnRebuildDirtyWidget = (element, _) {
    if (element.widget is ListTile) rows++;
  };
  try {
    await action();
  } finally {
    debugOnRebuildDirtyWidget = null;
  }
  return rows;
}

void _expectMarkedInView(WidgetTester tester, String name) {
  final marked = find.byWidgetPredicate(
    (widget) => widget is ListTile && widget.tileColor != null,
  );
  expect(marked, findsOneWidget, reason: '$name is on screen');
  expect(_nameOf(tester.widget<ListTile>(marked)), name);
  final row = tester.getRect(marked);
  final list = tester.getRect(_list);
  expect(row.top, greaterThanOrEqualTo(list.top));
  expect(row.bottom, lessThanOrEqualTo(list.bottom));
  final add = find.byType(FloatingActionButton);
  if (add.evaluate().isNotEmpty) {
    expect(row.bottom, lessThanOrEqualTo(tester.getRect(add).top));
  }
}

Future<void> _saveEditor(WidgetTester tester, String text) async {
  await tester.enterText(
    find.descendant(
      of: find.byType(RemoteTextEditorScreen),
      matching: find.byType(TextField),
    ),
    text,
  );
  await tester.pump();
  await tester.tap(find.widgetWithText(TextButton, 'Save'));
  await tester.pumpAndSettle();
}

Future<void> _startSelecting(WidgetTester tester) async {
  if (findTooltip('Show filter bar').evaluate().isNotEmpty) {
    await tester.tap(findTooltip('Show filter bar'));
    await tester.pumpAndSettle();
  }
  await tester.tap(findTooltip('Select files'));
  await tester.pumpAndSettle();
}

/// Plays a host that unpacks an archive holding only [name], a file or an
/// empty folder.
RemoteCommandRunner _unzips(
  InMemorySftpClient server,
  String name, {
  bool isFolder = false,
}) {
  void put(String path) => isFolder
      ? server.directories.add(path)
      : server.writeFile(path, utf8.encode('text\n'));
  return (script, {required timeout, required maxOutputBytes}) async {
    final marker = RegExp("m='([^']+)'").firstMatch(script)!.group(1);
    final scratch = RegExp(r'\.monkeyssh-extract-[0-9a-f]+')
        .firstMatch(script)!
        .group(0);
    var output = '';
    if (script.contains('command -v')) {
      output = '4242';
    } else if (script.contains('unzip -Z1')) {
      output = isFolder ? '$name/' : name;
    } else if (script.contains('unzip -Z ')) {
      output = isFolder
          ? 'drwxr-xr-x  3.0 unx        0 bx stor 26-Oct-01 12:00 $name/'
          : '-rw-r--r--  3.0 unx       10 tx defN 26-Oct-01 12:00 $name';
    } else if (script.contains('unzip -qq')) {
      server.directories.add('$_home/$scratch/out');
      put('$_home/$scratch/out/$name');
    } else if (script.contains('mv -- ')) {
      put('$_home/$name');
    }
    return RemoteCommandResult(exitCode: 0, stdout: '$output\n$marker 0\n');
  };
}

void main() {
  group('the file that was opened or made is in view, among', () {
    // A phone on its side shows too few rows for a wrong height to go
    // unnoticed among 60 names.
    for (final (count, size) in [
      (60, _phoneOnItsSide),
      (1000, _phone),
      (10000, _phone),
    ]) {
      final middle = count ~/ 2;

      testWidgets('$count names, for a path from the terminal', (tester) async {
        // Too large to open, so the list stays on screen.
        final server = _host(files: count)
          ..writeFile(
            '$_home/${_fileName(middle)}',
            Uint8List(10 * 1024 * 1024 + 1),
          );
        final built = await _rowsBuiltDuring(
          () => _open(
            tester,
            server,
            size: size,
            path: '$_home/${_fileName(middle)}',
          ),
        );
        _expectMarkedInView(tester, _fileName(middle));
        expect(built, lessThan(250));
        await _close(tester);
      });

      testWidgets('$count names, for a path whose editor closes', (
        tester,
      ) async {
        await _open(
          tester,
          _host(files: count),
          size: size,
          path: '$_home/${_fileName(middle)}',
        );
        expect(find.byType(RemoteTextEditorScreen), findsOneWidget);
        final built = await _rowsBuiltDuring(() async {
          await tester.tap(findTooltip('Close editor'));
          await tester.pumpAndSettle();
        });
        _expectMarkedInView(tester, _fileName(middle));
        expect(built, lessThan(250));
        await _close(tester);
      });

      testWidgets('$count names, for a new file', (tester) async {
        final server = _host(files: count);
        await _open(tester, server, size: size);
        await tester.tap(findTooltip('Add to folder'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('New file'));
        await tester.pumpAndSettle();
        final name = '${_fileName(middle)}-new.txt';
        await tester.enterText(
          find.byKey(const ValueKey('sftpNewFileNameField')),
          name,
        );
        await tester.pump();
        await tester.tap(find.text('Create & edit'));
        await tester.pumpAndSettle();
        final built = await _rowsBuiltDuring(() => _saveEditor(tester, 'new'));
        _expectMarkedInView(tester, name);
        expect(built, lessThan(250));
        await _close(tester);
      });

      testWidgets('$count names, for a saved copy', (tester) async {
        final server = _host(files: count);
        final path = '$_home/${_fileName(middle)}';
        await _open(tester, server, size: size, path: path);
        server.writeFile(path, utf8.encode('changed on the host\n'));
        await _saveEditor(tester, 'from the phone\n');
        final built = await _rowsBuiltDuring(() async {
          await tester.tap(find.text('Save as a copy'));
          await tester.pumpAndSettle();
        });
        _expectMarkedInView(
          tester,
          _fileName(middle).replaceFirst('.txt', ' (copy).txt'),
        );
        expect(built, lessThan(250));
        await _close(tester);
      });

      testWidgets('$count names, for an extracted archive', (tester) async {
        final server = _host(files: count, more: ['archive.zip']);
        final name = '${_fileName(middle)}-unzipped.txt';
        await _open(tester, server, size: size, runner: _unzips(server, name));
        await tester.ensureVisible(find.text('archive.zip'));
        await tester.pumpAndSettle();
        await tester.longPress(find.text('archive.zip'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Extract here'));
        await tester.pumpAndSettle();
        final built = await _rowsBuiltDuring(() async {
          await tester.tap(find.text('Extract here'));
          await tester.pumpAndSettle();
        });
        _expectMarkedInView(tester, name);
        expect(built, lessThan(250));
        await _close(tester);
      });
    }

    testWidgets('folders and files of other heights, in large text', (
      tester,
    ) async {
      final server = _host(folders: 300, files: 300, more: ['archive.zip']);
      final folder = '${_folderName(150)}-unzipped';
      await _open(
        tester,
        server,
        size: const Size(320, 568),
        textScale: 3,
        path: '$_home/${_fileName(200)}',
        runner: _unzips(server, folder, isFolder: true),
      );
      await tester.tap(findTooltip('Close editor'));
      await tester.pumpAndSettle();
      _expectMarkedInView(tester, _fileName(200));

      // The archive is the first file, some way up.
      final archive = find.text('archive.zip');
      await tester.scrollUntilVisible(
        archive,
        -400,
        scrollable: _list,
        maxScrolls: 100,
      );
      await tester.pumpAndSettle();
      await tester.longPress(archive);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Extract here'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Extract here'));
      await tester.pumpAndSettle();
      _expectMarkedInView(tester, folder);
      await _close(tester);
    });

    // The heights of the first rows say little about those further down.
    for (final (where, refused) in <(String, bool Function(int))>[
      ('here and there', (i) => i % 7 < 3),
      ('at the start', (i) => i < 1000),
      ('at the end', (i) => i >= 1000),
    ]) {
      testWidgets('files a picker gives reasons to refuse, $where', (
        tester,
      ) async {
        final constraints = RemoteFilePickerConstraints(
          selectionAvailability: (file) =>
              refused(int.parse(file.remotePath.split(RegExp('[-.]'))[1]))
              ? 'This file is too large to attach, so it is only listed here '
                    'to say why it cannot be picked.'
              : null,
        );
        for (final wanted in [900, 1700, 1999]) {
          await _open(
            tester,
            _host(files: 2000),
            path: '$_home/${_fileName(wanted)}',
            constraints: constraints,
          );
          _expectMarkedInView(tester, _fileName(wanted));
          await _close(tester);
        }
      });
    }

    testWidgets('files a picker refuses, unless the user scrolls first', (
      tester,
    ) async {
      await _open(
        tester,
        _host(files: 2000),
        path: '$_home/${_fileName(1700)}',
        constraints: RemoteFilePickerConstraints(
          selectionAvailability: (file) =>
              file.remotePath.compareTo('$_home/${_fileName(1000)}') < 0
              ? null
              : 'This file is too large to attach, so it is only listed here '
                    'to say why it cannot be picked.',
        ),
        settle: false,
      );
      for (var i = 0; i < 100; i++) {
        await tester.pump(const Duration(milliseconds: 10));
        if (_list.evaluate().isNotEmpty && _position(tester).pixels > 0) break;
      }
      // The first guess falls short, and the next frame would go on.
      expect(_position(tester).pixels, greaterThan(0));
      expect(
        _rows(tester).map((row) => row.name),
        isNot(contains(_fileName(1700))),
      );
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: tester.getCenter(_list),
          scrollDelta: const Offset(0, -300),
        ),
      );
      final place = _position(tester).pixels;
      await tester.pumpAndSettle();
      expect(_position(tester).pixels, place);
      await _close(tester);
    });

    testWidgets('names with too many characters to measure', (tester) async {
      final names = [
        for (var i = 0; i < 1000; i++)
          '${String.fromCharCode(0x4e00 + i)}-${_fileName(i)}',
      ];
      final server = _host(folders: 0, more: names);
      server.directories.addAll([for (final n in names) '$_home/folder-$n']);
      for (final wanted in [names[0], names[500], names[999]]) {
        await _open(tester, server, path: '$_home/$wanted');
        await tester.tap(findTooltip('Close editor'));
        await tester.pumpAndSettle();
        _expectMarkedInView(tester, wanted);
        await _close(tester);
      }
    });

    testWidgets('files in the app’s own picker', (tester) async {
      final built = await _rowsBuiltDuring(
        () => _open(
          tester,
          _host(files: 1000),
          path: '$_home/${_fileName(700)}',
          constraints: const RemoteFilePickerConstraints(allowMultiple: true),
        ),
      );
      _expectMarkedInView(tester, _fileName(700));
      expect(built, lessThan(250));
      await _close(tester);
    });
  });

  testWidgets('a jump through 10,000 names builds only the rows it shows', (
    tester,
  ) async {
    await _open(tester, _host(folders: 500, files: 9500));
    for (final selecting in [false, true]) {
      if (selecting) await _startSelecting(tester);
      for (final part in [1.0, 0.0, 0.5, 0.02]) {
        final built = await _rowsBuiltDuring(
          () => _scrollTo(tester, _position(tester).maxScrollExtent * part),
        );
        expect(built, lessThan(60), reason: 'selecting: $selecting, to $part');
      }
    }
    await _scrollTo(tester, _position(tester).maxScrollExtent);
    expect(_rows(tester).last.name, _fileName(9499));
    await _close(tester);
  });

  testWidgets('rows that arrive while the list moves fall into place', (
    tester,
  ) async {
    final server = _host(folders: 50, files: 950);
    await _open(tester, server);
    List<String> namesOf(Iterable<String> paths) => [
      for (final path in paths)
        if (path.startsWith('$_home/')) path.substring(_home.length + 1),
    ]..sort();
    var names = <String>[];

    /// Every row on screen is where its turn in the folder puts it.
    void expectInPlace() {
      final list = tester.getRect(_list);
      final rows = _rows(tester);
      // The Add button has 88 pixels below the last row.
      expect(rows.length, greaterThanOrEqualTo((list.height - 88) ~/ 52));
      for (final (:name, :rect) in rows) {
        expect(
          rect.top - list.top + _position(tester).pixels,
          closeTo(names.indexOf(name) * 52, 0.01),
          reason: name,
        );
      }
    }

    /// Moves the list for a while, and lets new rows arrive in the middle.
    Future<void> expectSteady(Future<void> Function() move) async {
      await tester.tap(findTooltip('Refresh'));
      final before = names;
      var last = _position(tester).pixels;
      for (var i = 0; i < 12; i++) {
        if (i == 6) {
          expect(names, same(before));
          names = namesOf(server.directories) + namesOf(server.files.keys);
          await tester.pump(const Duration(milliseconds: 50));
        }
        await move();
        expectInPlace();
        final now = _position(tester).pixels;
        expect(now - last, inExclusiveRange(0, 200));
        last = now;
      }
    }

    names = namesOf(server.directories) + namesOf(server.files.keys);
    await _scrollTo(tester, 40 * 52);
    expectInPlace();

    // Under a finger, with rows added above and below.
    for (var i = 0; i < 300; i++) {
      server.directories.add('$_home/another-folder-$i');
      server.writeFile('$_home/zz-another-file-$i.txt', const []);
    }
    final finger = await tester.startGesture(tester.getCenter(_list));
    await finger.moveBy(const Offset(0, -30));
    await tester.pump();
    await expectSteady(() async {
      await finger.moveBy(const Offset(0, -25));
      await tester.pump(const Duration(milliseconds: 4));
    });
    await finger.up();
    await tester.pumpAndSettle();
    expectInPlace();

    // In a fling, with rows taken away above and below.
    server.directories.removeWhere((path) => path.contains('another'));
    server.files.removeWhere((path, _) => path.contains('another'));
    await tester.fling(_list, const Offset(0, -200), 3000);
    await tester.pump();
    await expectSteady(() => tester.pump(const Duration(milliseconds: 4)));
    await tester.pumpAndSettle();
    expectInPlace();

    // In a fling, with text that grows: the same rows go by.
    await tester.fling(_list, const Offset(0, -200), 3000);
    final row = names.indexOf(_top(tester).$1);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    await tester.pump(const Duration(milliseconds: 4));
    expect(names.indexOf(_top(tester).$1), inInclusiveRange(row, row + 1));
    await tester.pumpAndSettle();
    expect(names.indexOf(_top(tester).$1), greaterThan(row + 1));
    tester.platformDispatcher.textScaleFactorTestValue = 1;
    await tester.pumpAndSettle();

    // Far down, with hardly any rows left.
    await _scrollTo(tester, _position(tester).maxScrollExtent - 1000);
    server.directories.removeWhere((path) => path.startsWith('$_home/'));
    server.files.removeWhere(
      (path, _) => path.compareTo('$_home/${_fileName(20)}') >= 0,
    );
    await tester.fling(_list, const Offset(0, -100), 1000);
    await tester.tap(findTooltip('Refresh'));
    await tester.pumpAndSettle();
    names = namesOf(server.files.keys);
    expect(names, hasLength(20));
    expect(_position(tester).outOfRange, isFalse);
    expectInPlace();
    await _close(tester);
  });

  testWidgets('starting and ending a selection keeps the place in the list', (
    tester,
  ) async {
    await _open(tester, _host(folders: 100, files: 400));
    await tester.tap(findTooltip('Show filter bar'));
    await tester.pumpAndSettle();
    for (final row in [0.0, 3.25, 50.5, 100.0, 130.75, 400.4]) {
      await _scrollTo(tester, row * 52);
      final before = _top(tester);
      await _startSelecting(tester);
      final (name, part) = _top(tester);
      expect(name, before.$1);
      expect(part, closeTo(before.$2, 0.001));
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(findTooltip('Select files'), findsOneWidget);
      expect(_position(tester).pixels, closeTo(row * 52, 0.5));
    }

    // At the end there is nothing below to fill the space with.
    await _scrollTo(tester, _position(tester).maxScrollExtent);
    await _startSelecting(tester);
    expect(_position(tester).outOfRange, isFalse);
    expect(_rows(tester).last.name, _fileName(399));
    await _close(tester);
  });

  testWidgets('turning a small phone or changing text size keeps the place', (
    tester,
  ) async {
    await _open(
      tester,
      _host(folders: 100, files: 400),
      size: const Size(320, 568),
    );
    for (final offset in [2000.0, 9000.0, 15000.0]) {
      _resize(tester, const Size(320, 568));
      await tester.pumpAndSettle();
      await _scrollTo(tester, offset);
      final before = _top(tester);
      for (final (size, scale) in [
        (const Size(568, 320), 1.0),
        (const Size(320, 568), 3.0),
        (const Size(568, 320), 2.0),
        (const Size(320, 568), 0.85),
      ]) {
        _resize(tester, size, textScale: scale);
        await tester.pumpAndSettle();
        final (name, part) = _top(tester);
        expect(name, before.$1, reason: '$size at $scale');
        expect(part, closeTo(before.$2, 0.001), reason: '$size at $scale');
      }
    }
    await _close(tester);
  });

  testWidgets('folders that a filter hid come back without a jolt', (
    tester,
  ) async {
    await _open(tester, _host(folders: 100, files: 400));
    await tester.tap(findTooltip('Show filter bar'));
    await tester.pumpAndSettle();
    final filter = find.byKey(const ValueKey('sftpFilterField'));
    await tester.enterText(filter, 'report');
    await tester.pumpAndSettle();
    expect(_rows(tester).first.name, _fileName(0));

    // The folders had another height when they were last on screen.
    tester.platformDispatcher.textScaleFactorTestValue = 4;
    await tester.pumpAndSettle();
    await _scrollTo(tester, 9000);
    await tester.enterText(filter, '');
    await tester.pumpAndSettle();
    expect(_position(tester).pixels, 9000);
    await _scrollTo(tester, 0);
    expect(_rows(tester).first.name, _folderName(0));
    expect(_rows(tester).first.rect.height, greaterThan(52));
    await _close(tester);
  });

  testWidgets('a screen reader finds the same rows, counts and actions', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    await _open(
      tester,
      _host(folders: 4, files: 40, more: ['.hidden']),
      showHidden: false,
    );

    List<SemanticsNode> nodes(bool Function(SemanticsNode) wanted) {
      final found = <SemanticsNode>[];
      bool visit(SemanticsNode node) {
        if (wanted(node)) found.add(node);
        node.visitChildren(visit);
        return true;
      }

      visit(
        tester
            .binding
            .renderViews
            .first
            .owner!
            .semanticsOwner!
            .rootSemanticsNode!,
      );
      return found;
    }

    SemanticsNode list() =>
        nodes((node) => node.getSemanticsData().scrollChildCount != null)
            .single;
    final names = [
      for (var i = 0; i < 4; i++) _folderName(i),
      for (var i = 0; i < 40; i++) _fileName(i),
    ];

    // 44 rows and the one that says what is hidden.
    expect(list().getSemanticsData().scrollChildCount, 45);
    expect(list().getSemanticsData().scrollIndex, 0);
    for (final offset in [0.0, 52.0 * 10, _position(tester).maxScrollExtent]) {
      await _scrollTo(tester, offset);
      await tester.pumpAndSettle();
      if (offset == 520) {
        expect(list().getSemanticsData().scrollIndex, 10);
      }
      final rows = nodes((node) => node.indexInParent != null)
        ..sort((a, b) => a.indexInParent!.compareTo(b.indexInParent!));
      expect(rows.length, greaterThan(10));
      for (final row in rows) {
        final index = row.indexInParent!;
        if (index == 44) {
          expect(row.toStringDeep(), contains('Show hidden files'));
          continue;
        }
        expect(row.toStringDeep(), contains(names[index]));
        expect(
          row.toStringDeep(),
          contains('More actions for ${names[index]}'),
        );
        expect(row.toStringDeep(), contains('longPress'));
      }
      expect(
        [for (final row in rows) row.indexInParent],
        [for (var i = 0; i < rows.length; i++) rows.first.indexInParent! + i],
      );
    }
    // A screen reader scrolls by the page, and to a row just off screen.
    await _scrollTo(tester, 0);
    await tester.pumpAndSettle();
    void perform(SemanticsNode node, SemanticsAction action) => tester
        .binding
        .renderViews
        .first
        .owner!
        .semanticsOwner!
        .performAction(node.id, action);
    perform(list(), SemanticsAction.scrollUp);
    await tester.pumpAndSettle();
    final page = _rows(tester);
    expect(page.first.name, isNot(names.first));
    expect(
      list().getSemanticsData().scrollIndex,
      names.indexOf(page.first.name),
    );
    final next = names.indexOf(page.last.name) + 1;
    perform(
      nodes((node) => node.indexInParent == next).single,
      SemanticsAction.showOnScreen,
    );
    await tester.pumpAndSettle();
    final shown = _rows(tester).singleWhere((row) => row.name == names[next]);
    expect(shown.rect.height, 52);
    expect(shown.rect.bottom, lessThanOrEqualTo(tester.getRect(_list).bottom));
    // Only names of this folder are read out.
    for (final node in nodes((node) => node.label.contains('More actions'))) {
      expect(names, contains(node.label.split(' ').last));
    }
    semantics.dispose();
    await _close(tester);
  });

  testWidgets('the Tab key only reaches rows that can be seen', (tester) async {
    await _open(tester, _host(folders: 2, files: 4));
    final names = <String>[];
    for (final node in FocusManager.instance.rootScope.traversalDescendants) {
      final row = node.context?.findAncestorWidgetOfExactType<ListTile>();
      if (row != null) names.add(_nameOf(row));
    }
    expect(names.toSet(), {
      for (var i = 0; i < 2; i++) _folderName(i),
      for (var i = 0; i < 4; i++) _fileName(i),
    });
    await _close(tester);
  });

  testWidgets('going between folders of every kind and back', (tester) async {
    final server = _host(folders: 3, files: 30);
    for (var i = 0; i < 40; i++) {
      server.directories.add('$_home/${_folderName(0)}/only-folders-$i');
      server.writeFile('$_home/${_folderName(1)}/only-files-$i.txt', const []);
    }
    await _open(tester, server);
    for (final folder in [0, 1, 2, 1, 0]) {
      final before = [for (final row in _rows(tester)) row.name];
      await tester.tap(find.text(_folderName(folder)));
      await tester.pump();
      await tester.pumpAndSettle();
      if (folder == 2) {
        expect(find.text('Nothing here yet.'), findsOneWidget);
      } else {
        await _scrollTo(tester, _position(tester).maxScrollExtent);
        expect(
          _rows(tester).last.name,
          startsWith(folder == 0 ? 'only-folders-' : 'only-files-'),
        );
      }
      await tester.tap(findTooltip('Back'));
      await tester.pump();
      await tester.pumpAndSettle();
      expect([for (final row in _rows(tester)) row.name], before);
    }
    await _close(tester);
  });

  testWidgets('filter, sort and refresh work from far down the list', (
    tester,
  ) async {
    final server = _host(folders: 20, files: 480, more: ['.hidden']);
    await _open(tester, server, showHidden: false);
    await tester.tap(findTooltip('Show filter bar'));
    await tester.pumpAndSettle();
    final filter = find.byKey(const ValueKey('sftpFilterField'));

    await _scrollTo(tester, _position(tester).maxScrollExtent);
    expect(find.textContaining('Show hidden files'), findsOneWidget);
    await tester.enterText(filter, '47');
    await tester.pumpAndSettle();
    expect(_position(tester).outOfRange, isFalse);
    expect(_rows(tester).last.name, _fileName(479));
    await tester.enterText(filter, 'batch-00001');
    await tester.pumpAndSettle();
    expect(_position(tester).outOfRange, isFalse);
    expect(_rows(tester).last.name, _folderName(19));
    await _scrollTo(tester, 0);
    expect(_rows(tester).first.name, _folderName(10));
    await tester.enterText(filter, '');
    await tester.pumpAndSettle();
    expect(_rows(tester).first.name, _folderName(0));

    await _scrollTo(tester, 5200);
    final place = _position(tester).pixels;
    await tester.longPress(find.byKey(const ValueKey('sftpSortViewButton')));
    await tester.pumpAndSettle();
    expect(_position(tester).pixels, place);
    expect(_top(tester).$1, _fileName(480 - 1 - 80));

    await _scrollTo(tester, 0);
    server.writeFile('$_home/zz-made-elsewhere.txt', const []);
    server.directories.add('$_home/zz-folder');
    await tester.fling(_list, const Offset(0, 400), 1000);
    await tester.pumpAndSettle();
    expect(_rows(tester).first.name, 'zz-folder');
    await _close(tester);
  });

  testWidgets('rows keep clear of the bar and the fold of iPhone Duo', (
    tester,
  ) async {
    await _open(tester, _host(folders: 50, files: 450));
    await _scrollTo(tester, 200 * 52 + 13);
    final before = _top(tester);
    for (final (size, padding) in [
      (const Size(466, 678), const FakeViewPadding(right: 84, bottom: 34)),
      (const Size(678, 466), const FakeViewPadding(left: 84, bottom: 34)),
      (const Size(951, 669), const FakeViewPadding(right: 84, bottom: 34)),
      (const Size(669, 951), const FakeViewPadding(top: 82, bottom: 34)),
    ]) {
      _resize(tester, size);
      tester.view.padding = padding;
      tester.view.viewPadding = padding;
      await tester.pumpAndSettle();
      expect(_top(tester).$1, before.$1);
      expect(_top(tester).$2, closeTo(before.$2, 0.001));
      for (final row in _rows(tester)) {
        expect(row.rect.left, padding.left);
        expect(row.rect.right, size.width - padding.right);
      }
    }
    await _close(tester);
  });

  group('with names in several scripts', () {
    // Inter plays the app's font, and JetBrains Mono, whose lines are taller,
    // the font of a script that Inter doesn't have.
    setUpAll(() async {
      for (final (family, file) in [
        ('JetBrains Mono', 'Inter'),
        ('Taller Script', 'JetBrainsMono'),
      ]) {
        final bytes = File('assets/fonts/$file.ttf').readAsBytesSync();
        final loader = FontLoader(family)
          ..addFont(Future.value(ByteData.sublistView(bytes)));
        await loader.load();
      }
    });

    // Without a line height, which hides the difference between these two
    // fonts, though not between all.
    final theme = FluttyTheme.dark.copyWith(
      listTileTheme: FluttyTheme.dark.listTileTheme.copyWith(
        titleTextStyle: const TextStyle(
          inherit: false,
          textBaseline: TextBaseline.alphabetic,
          fontFamilyFallback: ['Taller Script'],
        ),
      ),
    );
    // So many characters that each row keeps a height of its own.
    final many = String.fromCharCodes([
      for (var i = 0; i < 300; i++) 0x4e00 + i,
    ]);

    testWidgets('a marked file is in view below folders of many heights', (
      tester,
    ) async {
      final server = _host(folders: 0, files: 300, more: ['archive.zip']);
      server.directories.addAll([
        '$_home/$many',
        for (var i = 0; i < 600; i++)
          '$_home/${i < 300 ? 'a-plain' : 'b-∀'}-$i',
      ]);
      for (final file in [0, 200]) {
        await _open(
          tester,
          server,
          textScale: 3,
          theme: theme,
          path: '$_home/${_fileName(file)}',
        );
        await tester.tap(findTooltip('Close editor'));
        await tester.pumpAndSettle();
        _expectMarkedInView(tester, _fileName(file));
        await _close(tester);
      }
    });

    testWidgets('every row is as tall as it wants to be', (tester) async {
      const latin = [
        'plain',
        'gjpqy|_',
        'a-name-too-long-for-any-phone-to-show',
      ];
      const other = ['∀∈∉', 'mixed-▓▒░'];
      // Inter has the first, but not its neighbor in Unicode.
      const neighbors = ['a-∂', 'b-∀'];
      final heights = <double>{};
      for (final (names, sameAsAlone) in [
        (latin, true),
        (latin + other, false),
        (latin + neighbors, false),
        ([...latin, ...other, many], true),
      ]) {
        for (final width in [320.0, 411.0, 800.0]) {
          for (final scale in [0.85, 1.0, 1.3, 2.0, 3.0]) {
            final server = _host(folders: 0, more: names);
            server.directories.addAll([for (final n in names) '$_home/d-$n']);
            await _open(
              tester,
              server,
              size: Size(width, 3000),
              textScale: scale,
              theme: theme,
            );
            for (final selecting in [false, true]) {
              if (selecting) await _startSelecting(tester);
              final rows = find.descendant(
                of: _list,
                matching: find.byType(ListTile),
              );
              expect(rows, findsNWidgets(names.length * 2));
              double? tallest;
              for (final element in rows.evaluate().toList().reversed) {
                final where =
                    '${_nameOf(element.widget as ListTile)}, '
                    'width $width, text $scale, selecting: $selecting';
                final row = find.byElementPredicate((e) => e == element);
                final box = tester.renderObject<RenderBox>(row);
                final alone = box
                    .getDryLayout(
                      BoxConstraints.tightFor(width: box.size.width),
                    )
                    .height;
                expect(
                  box.size.height,
                  greaterThanOrEqualTo(alone),
                  reason: where,
                );
                if (sameAsAlone) expect(box.size.height, alone, reason: where);
                if (alone == box.size.height) tallest = alone;
                if (scale == 3 && width == 320) heights.add(alone);
                for (final text
                    in find
                        .descendant(of: row, matching: find.byType(RichText))
                        .evaluate()) {
                  final rect = tester.getRect(
                    find.byElementPredicate((e) => e == text),
                  );
                  final around = tester.getRect(row);
                  expect(
                    rect.top,
                    greaterThanOrEqualTo(around.top),
                    reason: where,
                  );
                  expect(
                    rect.bottom,
                    lessThanOrEqualTo(around.bottom),
                    reason: where,
                  );
                }
              }
              expect(
                tallest,
                isNotNull,
                reason: 'no row is taller than needed',
              );
            }
            await _close(tester);
          }
        }
      }
      // Folders and files, each with and without the taller font.
      expect(heights.length, greaterThanOrEqualTo(4));
    });
  });
}
