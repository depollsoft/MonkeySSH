import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/presentation/widgets/panel_header.dart';

/// The header above the open window list.
Finder windowsHeader() => find.byWidgetPredicate(
  (widget) => widget is PanelHeader && widget.title == 'windows',
);

/// Always asks before a window closes, and saves nothing.
class AlwaysConfirmCloseNotifier extends ConfirmMuxWindowCloseNotifier {
  @override
  bool build() => true;

  @override
  Future<void> setEnabled({required bool enabled}) async {
    state = enabled;
  }
}
