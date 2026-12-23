import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/database/database.dart';
import '../../data/repositories/host_repository.dart';
import '../../data/repositories/port_forward_repository.dart';
import '../widgets/brand_error_state.dart';
import '../widgets/host_port_forward_editor_sheet.dart';
import '../widgets/system_vertical_bar.dart';

/// Screen for adding or editing a port forward rule.
class PortForwardEditScreen extends ConsumerStatefulWidget {
  /// Creates a new [PortForwardEditScreen].
  const PortForwardEditScreen({this.portForwardId, super.key});

  /// The port forward ID to edit, or null for a new port forward.
  final int? portForwardId;

  @override
  ConsumerState<PortForwardEditScreen> createState() =>
      _PortForwardEditScreenState();
}

class _PortForwardEditScreenState extends ConsumerState<PortForwardEditScreen> {
  bool _isLoading = true;
  String? _loadError;
  bool _canRetryLoad = false;
  PortForward? _existing;
  List<Host> _hosts = [];

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  void _retryLoad() {
    setState(() {
      _isLoading = true;
      _loadError = null;
      _canRetryLoad = false;
    });
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      _hosts = await ref.read(hostRepositoryProvider).getAll();
      if (!mounted) return;
      if (widget.portForwardId != null) {
        _existing = await ref
            .read(portForwardRepositoryProvider)
            .getById(widget.portForwardId!);
        if (_existing == null) {
          _loadError = 'Port forward not found.';
          _canRetryLoad = false;
        }
      }
    } on Object {
      _loadError = 'Could not load port forward. Try again.';
      _canRetryLoad = true;
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: VerticalBarAppBar(
      AppBar(
        title: Text(
          widget.portForwardId != null
              ? 'Edit Port Forward'
              : 'Add Port Forward',
        ),
      ),
    ),
    body: SafeArea(
      top: false,
      bottom: false,
      child: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : _loadError != null
          ? BrandErrorState(
              title: _canRetryLoad
                  ? 'couldn’t load port forward'
                  : 'port forward not found',
              message: _loadError,
              onRetry: _canRetryLoad ? _retryLoad : null,
            )
          : PortForwardEditorForm(
              hosts: _hosts,
              existing: _existing,
              onSaved: (result) {
                final messenger = ScaffoldMessenger.of(context);
                context.pop();
                messenger.showSnackBar(SnackBar(content: Text(result.message)));
              },
            ),
    ),
  );
}
