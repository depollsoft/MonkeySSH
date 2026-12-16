import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../data/database/database.dart';
import '../providers/entity_list_providers.dart';
import '../widgets/brand_error_state.dart';
import '../widgets/brand_list_skeleton.dart';
import '../widgets/key_details_sheet.dart';
import '../widgets/system_vertical_bar.dart';
import 'home_screen.dart';

/// Screen displaying list of SSH keys.
class KeysScreen extends ConsumerWidget {
  /// Creates a new [KeysScreen].
  const KeysScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final keysAsync = ref.watch(allKeysProvider);

    return Scaffold(
      appBar: VerticalBarAppBar(AppBar(title: const Text('SSH Keys'))),
      body: SafeArea(
        top: false,
        bottom: false,
        child: keysAsync.when(
          loading: () => const BrandListSkeleton(),
          error: (error, stack) => BrandErrorState(
            title: 'couldn’t load keys',
            message: 'Your SSH keys didn’t load.',
            onRetry: () => ref.invalidate(allKeysProvider),
          ),
          data: (keys) => _buildKeysList(context, keys),
        ),
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => context.push('/keys/add'),
        icon: const Icon(Icons.add),
        label: const Text('Add Key'),
      ),
    );
  }

  Widget _buildKeysList(BuildContext context, List<SshKey> keys) {
    if (keys.isEmpty) {
      return buildKeysEmptyState(context);
    }

    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 88),
      itemCount: keys.length,
      itemBuilder: (context, index) {
        final key = keys[index];
        return SavedKeyRow(sshKey: key);
      },
    );
  }
}
