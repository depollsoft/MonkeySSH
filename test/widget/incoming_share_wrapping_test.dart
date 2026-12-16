import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/presentation/models/incoming_share.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/widgets/incoming_share_picker.dart';

import '../helpers/test_fixtures.dart';
import '../support/fake_acp_session_manager.dart';

class _Unlocked extends AuthStateNotifier {
  @override
  AuthState build() => AuthState.unlocked;
}

Future<void> _pumpPicker(
  WidgetTester tester, {
  required Host host,
  required double width,
  required double scale,
  TextDirection direction = TextDirection.ltr,
}) async {
  await tester.binding.setSurfaceSize(Size(width, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final manager = FakeAcpSessionManager(
    sessions: [
      fakeAcpSession(
        title: 'Fix checkout on mobile',
        providerLabel: 'Claude Code',
        cwd: '/work/storefront',
      ),
    ],
  );
  addTearDown(manager.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        authStateProvider.overrideWith(_Unlocked.new),
        allHostsProvider.overrideWith((_) => Stream.value([host])),
        acpSessionManagerProvider.overrideWithValue(manager),
      ],
      child: MaterialApp(
        theme: FluttyTheme.dark,
        home: Builder(
          builder: (context) => Directionality(
            textDirection: direction,
            child: MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(scale)),
              child: Scaffold(
                body: IncomingSharePicker(
                  item: IncomingShare.decode({
                    'name': 'Checkout error.png',
                    'bytes': Uint8List(328550),
                  }),
                  expiresAt: DateTime(2026, 12, 13, 10, 37),
                  onAddHost: () {},
                  onSessionSheet: (_, {onRevoke}) => true,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _showHosts(WidgetTester tester) async {
  final action = find.text('Upload file with SFTP…');
  await tester.ensureVisible(action);
  await tester.tap(action);
  await tester.pumpAndSettle();
}

void _expectSingleLine(WidgetTester tester, Finder finder) {
  final paragraph = tester.renderObject<RenderParagraph>(finder);
  final boxes = paragraph.getBoxesForSelection(
    TextSelection(
      baseOffset: 0,
      extentOffset: paragraph.text.toPlainText().length,
    ),
  );
  expect(boxes.map((box) => box.top).toSet(), hasLength(1));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    for (final entry in {
      'Inter': 'assets/fonts/Inter.ttf',
      'JetBrains Mono': 'assets/fonts/JetBrainsMono.ttf',
      'MaterialIcons': 'fonts/MaterialIcons-Regular.otf',
    }.entries) {
      await (FontLoader(
        entry.key,
      )..addFont(rootBundle.load(entry.value))).load();
    }
  });

  testWidgets('share wrapping keeps expiry and the host together at 145%', (
    tester,
  ) async {
    await _pumpPicker(
      tester,
      host: testHost(
        label: 'Staging',
        username: 'demo',
        hostname: 'stage.example.org',
      ),
      width: 344,
      scale: 1.45,
    );
    final size = find.text('321 KB');
    final expiry = find.text('Expires at');
    final time = find.textContaining('10:37');
    _expectSingleLine(tester, size);
    _expectSingleLine(tester, time);
    expect(
      tester.getTopLeft(expiry).dy,
      greaterThan(tester.getTopLeft(size).dy),
    );
    expect(tester.getTopLeft(expiry).dy, tester.getTopLeft(time).dy);
    await _showHosts(tester);
    _expectSingleLine(tester, find.text('stage.example.org'));
    expect(
      tester.getTopLeft(find.text('stage.example.org')).dy,
      greaterThan(tester.getTopLeft(find.text('demo@')).dy),
    );
    expect(
      find.bySemanticsLabel(RegExp(r'demo@stage\.example\.org')),
      findsOneWidget,
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('share wrapping moves the whole folder to a new line on iOS', (
    tester,
  ) async {
    await _pumpPicker(
      tester,
      host: testHost(label: 'Build Mac'),
      width: 390,
      scale: 1,
    );
    final folder = find.text('…/storefront');
    _expectSingleLine(tester, folder);
    expect(
      tester.getTopLeft(folder).dy,
      greaterThan(tester.getTopLeft(find.text('Build Mac · Claude Code')).dy),
    );
    expect(
      find.bySemanticsLabel(RegExp('Build Mac · Claude Code · …/storefront')),
      findsOneWidget,
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final (host, port, display, suffix) in [
    ('2001:db8::1:2222', 22, '[2001:db8::1:2222]', ''),
    ('2001:db8::1', 2222, '[2001:db8::1]', ':2222'),
    ('[2001:db8::1]', 2222, '[2001:db8::1]', ':2222'),
  ]) {
    testWidgets('share wrapping distinguishes IPv6 $host on port $port', (
      tester,
    ) async {
      await _pumpPicker(
        tester,
        host: testHost(username: 'dev', hostname: host, port: port),
        width: 344,
        scale: 1.45,
      );
      await _showHosts(tester);
      expect(find.text(display), findsOneWidget);
      if (suffix.isNotEmpty) expect(find.text(suffix), findsOneWidget);
      expect(
        find.bySemanticsLabel(RegExp(RegExp.escape('dev@$display$suffix'))),
        findsOneWidget,
      );
    });
  }

  testWidgets(
    'share wrapping preserves a long address and port in an RTL sheet',
    (tester) async {
      const user = 'test+ops@realm';
      final domain = '${'a' * 60}.example.org';
      await _pumpPicker(
        tester,
        host: testHost(username: user, hostname: domain, port: 2202),
        width: 320,
        scale: 2,
        direction: TextDirection.rtl,
      );
      await _showHosts(tester);
      expect(
        find.bySemanticsLabel(RegExp(RegExp.escape('$user@$domain:2202'))),
        findsOneWidget,
      );
      expect(find.text('$user@'), findsOneWidget);
      expect(find.text(domain), findsOneWidget);
      expect(find.text(':2202'), findsOneWidget);
      expect(
        Directionality.of(tester.element(find.text('upload to host'))),
        TextDirection.rtl,
      );
      expect(
        MediaQuery.textScalerOf(tester.element(find.text(domain))).scale(14),
        28,
      );
    },
  );
}
