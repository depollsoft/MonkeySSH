import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../app/routes.dart';
import '../../../domain/services/app_privacy_cover_service.dart';
import '../../../domain/services/auth_service.dart';
import '../../../domain/services/settings_service.dart';
import '../../../domain/services/telemetry_service.dart';
import '../../widgets/pin_retry_button.dart';
import '../settings_labels.dart';
import 'settings_components.dart';
import 'settings_selection.dart';

final _privacyPolicyUri = Uri.parse(
  'https://github.com/depollsoft/MonkeySSH/blob/main/docs/privacy-policy.md',
);

final _biometricSettingsStateProvider =
    FutureProvider.autoDispose<_BiometricSettingsState>((ref) async {
      final authService = ref.watch(authServiceProvider);
      final availability = await authService.getBiometricAvailability();
      final isEnabled = await authService.isBiometricEnabled();

      return _BiometricSettingsState(
        availability: availability,
        isEnabled: isEnabled,
      );
    });

class _BiometricSettingsState {
  const _BiometricSettingsState({
    required this.availability,
    required this.isEnabled,
  });

  final BiometricAvailability availability;
  final bool isEnabled;

  bool get canAuthenticateWithBiometrics =>
      availability.canAuthenticateWithBiometrics;

  bool get needsBiometricEnrollment => availability.needsBiometricEnrollment;
}

/// Security & Privacy category body: app lock (PIN, biometrics, auto-lock)
/// and opt-in telemetry controls.
class SecurityPrivacySettingsBody extends ConsumerWidget {
  /// Creates a [SecurityPrivacySettingsBody].
  const SecurityPrivacySettingsBody({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final secondary = settingsSecondaryColor(context);
    final authState = ref.watch(authStateProvider);
    final isAuthKnown = authState != AuthState.unknown;
    final isAuthConfigured =
        authState == AuthState.locked || authState == AuthState.unlocked;
    final autoLockTimeout = ref.watch(autoLockTimeoutNotifierProvider);
    final appSwitcherPrivacyCoverEnabled = ref.watch(
      effectiveAppSwitcherPrivacyCoverProvider,
    );
    final biometricSettings = ref.watch(_biometricSettingsStateProvider);
    final telemetryService = ref.watch(telemetryServiceProvider);
    final telemetryCollectionEnabled = ref.watch(
      telemetryCollectionNotifierProvider,
    );

    final showRecheckBiometrics = biometricSettings.maybeWhen(
      data: (state) => isAuthConfigured && state.needsBiometricEnrollment,
      orElse: () => false,
    );

    return SettingsDetailList(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
      children: [
        const SettingsSectionHeader(title: 'app lock', topPadding: 12),
        SettingsGroupCard(
          children: [
            if (isAuthConfigured)
              ListTile(
                leading: Icon(Icons.pin_outlined, size: 22, color: secondary),
                title: const Text('Change PIN'),
                subtitle: Text(
                  'Update your PIN code',
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontSize: 13,
                    color: secondary,
                  ),
                ),
                trailing: Icon(
                  Icons.chevron_right_rounded,
                  size: 20,
                  color: secondary.withAlpha(180),
                ),
                onTap: () => _showChangePinDialog(context),
              ).forSetting(SettingsControl.appLock)
            else
              ListTile(
                leading: Icon(Icons.lock_outline, size: 22, color: secondary),
                title: const Text('Set up app lock'),
                subtitle: Text(
                  isAuthKnown
                      ? 'Protect the app with a PIN and optional biometrics'
                      : 'Checking security status',
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontSize: 13,
                    color: secondary,
                  ),
                ),
                trailing: isAuthKnown
                    ? Icon(
                        Icons.chevron_right_rounded,
                        size: 20,
                        color: secondary.withAlpha(180),
                      )
                    : null,
                onTap: isAuthKnown
                    ? () => context.pushNamed(Routes.authSetup)
                    : null,
              ).forSetting(SettingsControl.appLock),
            biometricSettings
                .when(
                  loading: () => SwitchListTile(
                    secondary: Icon(
                      Icons.fingerprint,
                      size: 22,
                      color: secondary,
                    ),
                    title: const Text('Biometric authentication'),
                    subtitle: Text(
                      'Checking biometric availability',
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontSize: 13,
                        color: secondary,
                      ),
                    ),
                    value: false,
                    onChanged: null,
                  ),
                  error: (_, _) => SwitchListTile(
                    secondary: Icon(
                      Icons.fingerprint,
                      size: 22,
                      color: secondary,
                    ),
                    title: const Text('Biometric authentication'),
                    subtitle: Text(
                      'Biometric status unavailable',
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontSize: 13,
                        color: secondary,
                      ),
                    ),
                    value: false,
                    onChanged: null,
                  ),
                  data: (state) => SwitchListTile(
                    secondary: Icon(
                      Icons.fingerprint,
                      size: 22,
                      color: secondary,
                    ),
                    title: const Text('Biometric authentication'),
                    subtitle: Text(
                      settingsBiometricSubtitle(
                        isAuthKnown: isAuthKnown,
                        isAuthConfigured: isAuthConfigured,
                        availability: state.availability,
                      ),
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontSize: 13,
                        color: secondary,
                      ),
                    ),
                    value:
                        state.isEnabled && state.canAuthenticateWithBiometrics,
                    onChanged:
                        state.canAuthenticateWithBiometrics && isAuthConfigured
                        ? (value) =>
                              unawaited(_toggleBiometric(context, ref, value))
                        : null,
                  ),
                )
                .forSetting(SettingsControl.biometric),
            if (showRecheckBiometrics)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 4,
                ),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () =>
                        ref.invalidate(_biometricSettingsStateProvider),
                    icon: const Icon(Icons.refresh, size: 18),
                    label: const Text('Re-check biometric status'),
                  ),
                ),
              ),
            ListTile(
              leading: Icon(Icons.timer_outlined, size: 22, color: secondary),
              title: const Text('Auto-lock timeout'),
              subtitle: Text(
                settingsAutoLockLabel(
                  isAuthKnown: isAuthKnown,
                  isAuthConfigured: isAuthConfigured,
                  autoLockTimeout: autoLockTimeout,
                ),
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: secondary,
                ),
              ),
              enabled: isAuthConfigured,
              trailing: isAuthConfigured
                  ? Icon(
                      Icons.chevron_right_rounded,
                      size: 20,
                      color: secondary.withAlpha(180),
                    )
                  : null,
              onTap: isAuthConfigured
                  ? () => _showAutoLockDialog(context, ref, autoLockTimeout)
                  : null,
            ).forSetting(SettingsControl.autoLock),
          ],
        ),
        const SettingsSectionHeader(title: 'privacy'),
        SettingsGroupCard(
          children: [
            if (supportsAppSwitcherPrivacyCover(theme.platform))
              SwitchListTile(
                secondary: Icon(
                  Icons.visibility_off_outlined,
                  size: 22,
                  color: secondary,
                ),
                title: const Text('Hide screen in app switcher'),
                subtitle: Text(
                  appSwitcherPrivacyCoverEnabled
                      ? 'Covers MonkeySSH in the app switcher'
                      : 'App switcher preview stays visible',
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontSize: 13,
                    color: secondary,
                  ),
                ),
                value: appSwitcherPrivacyCoverEnabled,
                onChanged: (value) {
                  unawaited(
                    ref
                        .read(appSwitcherPrivacyCoverNotifierProvider.notifier)
                        .setEnabled(enabled: value),
                  );
                },
              ).forSetting(SettingsControl.privacyCover),
            SwitchListTile(
              secondary: Icon(
                Icons.insights_outlined,
                size: 22,
                color: secondary,
              ),
              title: const Text('Share analytics and crash reports'),
              subtitle: Text(
                settingsTelemetrySubtitle(
                  status: telemetryService.status,
                  enabled: telemetryCollectionEnabled,
                ),
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: secondary,
                ),
              ),
              value: telemetryService.isAvailable && telemetryCollectionEnabled,
              onChanged: telemetryService.isAvailable
                  ? (value) {
                      unawaited(
                        ref
                            .read(telemetryCollectionNotifierProvider.notifier)
                            .setEnabled(enabled: value),
                      );
                    }
                  : null,
            ).forSetting(SettingsControl.analytics),
            ListTile(
              leading: Icon(
                Icons.privacy_tip_outlined,
                size: 22,
                color: secondary,
              ),
              title: const Text('Privacy Policy'),
              subtitle: Text(
                'Read how MonkeySSH handles your data',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: 13,
                  color: secondary,
                ),
              ),
              trailing: Icon(
                Icons.open_in_new_rounded,
                size: 18,
                color: secondary.withAlpha(180),
              ),
              onTap: () => unawaited(_openPrivacyPolicy(context)),
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _openPrivacyPolicy(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    var didOpen = false;
    try {
      didOpen = await launchUrl(
        _privacyPolicyUri,
        mode: LaunchMode.externalApplication,
      );
    } on PlatformException {
      didOpen = false;
    }
    if (!didOpen && context.mounted) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Could not open the privacy policy.')),
      );
    }
  }

  void _showChangePinDialog(BuildContext context) {
    unawaited(
      showDialog<void>(
        context: context,
        builder: (context) => const _ChangePinDialog(),
      ),
    );
  }

  Future<void> _toggleBiometric(
    BuildContext context,
    WidgetRef ref,
    bool value,
  ) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final authService = ref.read(authServiceProvider);
    await authService.setBiometricEnabled(enabled: value);
    container.invalidate(_biometricSettingsStateProvider);
  }

  void _showAutoLockDialog(
    BuildContext context,
    WidgetRef ref,
    int current,
  ) => showSettingsChoiceDialog(
    context: context,
    title: 'Auto-lock timeout',
    current: current,
    options: const [0, 1, 2, 5, 10, 15, 30],
    label: (minutes) =>
        minutes == 0 ? 'Disabled' : '$minutes minute${minutes == 1 ? '' : 's'}',
    onSelected: ref.read(autoLockTimeoutNotifierProvider.notifier).setTimeout,
  );
}

class _ChangePinDialog extends ConsumerStatefulWidget {
  const _ChangePinDialog();

  @override
  ConsumerState<_ChangePinDialog> createState() => _ChangePinDialogState();
}

class _ChangePinDialogState extends ConsumerState<_ChangePinDialog> {
  final _currentPinController = TextEditingController();
  final _newPinController = TextEditingController();
  final _confirmPinController = TextEditingController();
  final _newPinFocusNode = FocusNode();
  final _confirmPinFocusNode = FocusNode();
  final _formKey = GlobalKey<FormState>();
  var _currentPinErrorText = '';
  var _isChanging = false;

  @override
  void dispose() {
    // The fields still need their controllers during the route's exit
    // animation, so they are owned here instead of by the caller.
    _currentPinController
      ..clear()
      ..dispose();
    _newPinController
      ..clear()
      ..dispose();
    _confirmPinController
      ..clear()
      ..dispose();
    _newPinFocusNode.dispose();
    _confirmPinFocusNode.dispose();
    super.dispose();
  }

  static String? _validateCurrentPin(String? value) {
    if (value?.isEmpty ?? true) return 'Required';
    return null;
  }

  static String? _validateNewPin(String? value) {
    if (value?.isEmpty ?? true) return 'Required';
    if (value!.length < 6) return 'PIN must be 6-8 digits';
    return null;
  }

  Future<void> _submit() async {
    if (_isChanging || ref.read(authServiceProvider).pinRetry.secondsLeft > 0) {
      return;
    }
    if (!(_formKey.currentState?.validate() ?? false)) {
      return;
    }

    setState(() {
      _currentPinErrorText = '';
      _isChanging = true;
    });

    bool success;
    try {
      success = await ref
          .read(authServiceProvider)
          .changePin(_currentPinController.text, _newPinController.text);
    } on Object catch (error, stackTrace) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'auth',
          context: ErrorDescription('while changing the app PIN from settings'),
        ),
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not change PIN. Try again.')),
        );
      }
      return;
    } finally {
      if (mounted) {
        setState(() => _isChanging = false);
      }
    }

    if (!mounted) return;

    if (success) {
      Navigator.pop(context);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('PIN changed successfully')));
      return;
    }

    setState(() => _currentPinErrorText = 'Current PIN is incorrect');
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Change PIN'),
    content: Form(
      key: _formKey,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextFormField(
            controller: _currentPinController,
            autofocus: true,
            textInputAction: TextInputAction.next,
            onFieldSubmitted: (_) => _newPinFocusNode.requestFocus(),
            decoration: const InputDecoration(
              labelText: 'Current PIN',
              counterText: '',
            ),
            forceErrorText: _currentPinErrorText.isEmpty
                ? null
                : _currentPinErrorText,
            obscureText: true,
            keyboardType: TextInputType.number,
            maxLength: 8,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            validator: _validateCurrentPin,
            onChanged: (_) {
              if (_currentPinErrorText.isEmpty) return;
              setState(() => _currentPinErrorText = '');
            },
          ),
          const SizedBox(height: 16),
          TextFormField(
            controller: _newPinController,
            focusNode: _newPinFocusNode,
            textInputAction: TextInputAction.next,
            onFieldSubmitted: (_) => _confirmPinFocusNode.requestFocus(),
            decoration: const InputDecoration(
              labelText: 'New PIN',
              counterText: '',
            ),
            obscureText: true,
            keyboardType: TextInputType.number,
            maxLength: 8,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            validator: _validateNewPin,
          ),
          const SizedBox(height: 16),
          TextFormField(
            controller: _confirmPinController,
            focusNode: _confirmPinFocusNode,
            textInputAction: TextInputAction.done,
            onFieldSubmitted: (_) {
              if (!_isChanging) {
                unawaited(_submit());
              }
            },
            decoration: const InputDecoration(
              labelText: 'Confirm new PIN',
              counterText: '',
            ),
            obscureText: true,
            keyboardType: TextInputType.number,
            maxLength: 8,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            validator: (v) {
              final pinValidationError = _validateNewPin(v);
              if (pinValidationError != null) return pinValidationError;
              if (v != _newPinController.text) {
                return 'PINs do not match';
              }
              return null;
            },
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: _isChanging ? null : () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      PinRetryButton(
        status: ref.watch(authServiceProvider).pinRetry,
        label: 'Change',
        onPressed: _isChanging ? null : _submit,
      ),
    ],
  );
}
