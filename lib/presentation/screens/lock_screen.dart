import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/app_metadata.dart';
import '../../app/theme.dart';
import '../../domain/services/auth_service.dart';
import '../widgets/cursor_block.dart';
import '../widgets/display_fold.dart';
import '../widgets/pin_retry_button.dart';

/// Lock screen for PIN/biometric authentication.
class LockScreen extends ConsumerStatefulWidget {
  /// Creates a new [LockScreen].
  const LockScreen({super.key});

  @override
  ConsumerState<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends ConsumerState<LockScreen> {
  final _pinController = TextEditingController();
  final _focusNode = FocusNode();
  // Moves the PIN field, rather than rebuilding it, when the keyboard
  // switches a fold between the spread and one page, so the field keeps
  // its focus and the keyboard stays up.
  final _pinFieldKey = GlobalKey();
  bool _isLoading = false;
  bool _isCheckingAuthMethod = true;
  bool _authMethodLoadFailed = false;
  String? _error;
  bool _showPin = false;
  AuthMethod _authMethod = AuthMethod.none;

  @override
  void initState() {
    super.initState();
    unawaited(_checkAuthMethod());
  }

  Future<void> _checkAuthMethod({bool refreshAuthState = false}) async {
    final authService = ref.read(authServiceProvider);
    try {
      final method = await authService.getAuthMethod();
      if (refreshAuthState) {
        await ref.read(authStateProvider.notifier).refresh();
      }
      if (!mounted) return;

      setState(() {
        _authMethod = method;
        _isCheckingAuthMethod = false;
        _authMethodLoadFailed = false;
      });

      // Auto-trigger biometric if available
      if (method == AuthMethod.biometric || method == AuthMethod.both) {
        unawaited(_authenticateWithBiometrics());
      }
    } on Object catch (error, stackTrace) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'auth',
          context: ErrorDescription(
            'while determining the available lock-screen authentication method',
          ),
        ),
      );
      if (!mounted) return;
      setState(() {
        _isCheckingAuthMethod = false;
        _authMethodLoadFailed = true;
      });
    }
  }

  Future<void> _authenticateWithBiometrics() async {
    setState(() {
      _isLoading = true;
      _error = null;
    });

    final success = await ref
        .read(authStateProvider.notifier)
        .unlockWithBiometrics();
    if (!mounted) return;

    setState(() {
      _isLoading = false;
      if (!success) {
        _error = 'Biometric authentication failed';
      }
    });
  }

  Future<void> _authenticateWithPin() async {
    if (_isLoading || ref.read(authServiceProvider).pinRetry.secondsLeft > 0) {
      return;
    }
    if (_pinController.text.isEmpty) {
      setState(() => _error = 'Enter your PIN');
      return;
    }

    setState(() {
      _isLoading = true;
      _error = null;
    });

    final bool success;
    try {
      success = await ref
          .read(authStateProvider.notifier)
          .unlockWithPin(_pinController.text);
    } on Object {
      if (!mounted) return;
      _pinController.clear();
      setState(() {
        _isLoading = false;
        _error = 'Could not check PIN. Try again.';
      });
      return;
    }
    if (!mounted) return;

    setState(() {
      _isLoading = false;
      if (!success) {
        _error = 'Incorrect PIN';
      }
    });
    if (!success) {
      _pinController.clear();
      unawaited(HapticFeedback.heavyImpact());
    }
  }

  @override
  void dispose() {
    _pinController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final authState = ref.watch(authStateProvider);
    final appName = ref.watch(appDisplayNameProvider);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isInitializing =
        authState == AuthState.unknown || _isCheckingAuthMethod;
    final isLockedWithoutAvailableAuth =
        authState == AuthState.locked &&
        !_isCheckingAuthMethod &&
        _authMethod == AuthMethod.none;
    final showAuthMethodError =
        authState != AuthState.unknown &&
        (_authMethodLoadFailed || isLockedWithoutAvailableAuth);
    final subtitle = switch ((isInitializing, showAuthMethodError)) {
      (true, _) => 'Checking your security settings…',
      (false, true) => 'Authentication data is unavailable or corrupted. The app will stay locked until authentication is ready.',
      (false, false) => switch (_authMethod) {
        AuthMethod.biometric => 'Authenticate with biometrics to unlock',
        AuthMethod.pin ||
        AuthMethod.both ||
        AuthMethod.none => 'Enter your PIN to unlock',
      },
    };

    final brand = <Widget>[
      // Logo/icon
      ClipRRect(
        borderRadius: BorderRadius.circular(24),
        child: Image.asset(
          'assets/icons/monkeyssh_icon.png',
          width: 112,
          height: 112,
        ),
      ),
      const SizedBox(height: 32),
      Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: appName,
              style: FluttyTheme.displayMono(
                fontSize: 24,
                color: colorScheme.onSurface,
              ),
            ),
            WidgetSpan(
              alignment: PlaceholderAlignment.baseline,
              baseline: TextBaseline.alphabetic,
              child: Padding(
                padding: const EdgeInsets.only(left: 6),
                child: CursorBlock(size: 24, color: colorScheme.primary),
              ),
            ),
          ],
        ),
        textAlign: TextAlign.center,
      ),
    ];
    final controls = <Widget>[
      Text(
        subtitle,
        style: theme.textTheme.bodyLarge?.copyWith(
          color: colorScheme.onSurfaceVariant,
        ),
        textAlign: TextAlign.center,
      ),
      const SizedBox(height: 48),

      if (isInitializing) ...[
        const CircularProgressIndicator(),
        const SizedBox(height: 24),
      ],

      // PIN input
      if (!isInitializing &&
          !showAuthMethodError &&
          (_authMethod == AuthMethod.pin ||
              _authMethod == AuthMethod.both)) ...[
        SizedBox(
          key: _pinFieldKey,
          width: double.infinity,
          child: TextField(
            controller: _pinController,
            focusNode: _focusNode,
            keyboardType: TextInputType.number,
            textAlign: TextAlign.center,
            obscureText: !_showPin,
            maxLength: 8,
            style: theme.textTheme.headlineSmall?.copyWith(letterSpacing: 8),
            decoration: InputDecoration(
              counterText: '',
              hintText: '••••',
              errorText: _error,
              prefixIcon: const SizedBox.shrink(),
              prefixIconConstraints: const BoxConstraints.tightFor(
                width: 48,
                height: 48,
              ),
              suffixIconConstraints: const BoxConstraints.tightFor(
                width: 48,
                height: 48,
              ),
              suffixIcon: IconButton(
                tooltip: _showPin ? 'Hide PIN' : 'Show PIN',
                icon: Icon(_showPin ? Icons.visibility_off : Icons.visibility),
                onPressed: () => setState(() => _showPin = !_showPin),
              ),
            ),
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            onSubmitted: (_) => _authenticateWithPin(),
          ),
        ),
        const SizedBox(height: 24),
        SizedBox(
          width: double.infinity,
          child: PinRetryButton(
            status: ref.watch(authServiceProvider).pinRetry,
            elevated: true,
            label: 'Unlock',
            onPressed: _isLoading ? null : _authenticateWithPin,
          ),
        ),
      ],

      // Biometric button
      if (!isInitializing &&
          !showAuthMethodError &&
          (_authMethod == AuthMethod.biometric ||
              _authMethod == AuthMethod.both)) ...[
        const SizedBox(height: 24),
        TextButton.icon(
          onPressed: _isLoading ? null : _authenticateWithBiometrics,
          icon: const Icon(Icons.fingerprint),
          label: const Text('Use biometrics'),
        ),
        // With a PIN field on screen, the field shows the error.
        if (_error case final error?
            when _authMethod == AuthMethod.biometric) ...[
          const SizedBox(height: 8),
          Text(
            error,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: colorScheme.error,
            ),
            textAlign: TextAlign.center,
          ),
        ],
      ],

      if (showAuthMethodError) ...[
        SizedBox(
          width: double.infinity,
          child: OutlinedButton(
            onPressed: () {
              setState(() {
                _isCheckingAuthMethod = true;
                _authMethodLoadFailed = false;
              });
              unawaited(_checkAuthMethod(refreshAuthState: true));
            },
            child: const Text('Retry'),
          ),
        ),
      ],
    ];
    final mediaQuery = MediaQuery.of(context);
    final fold = resolveDisplayFold(mediaQuery);
    // Propped up, the keyboard rises over the bottom page; once it leaves
    // too little of that page for the PIN, the PIN moves to the top page.
    final keyboardTop = mediaQuery.size.height - mediaQuery.viewInsets.bottom;
    if (fold != null &&
        (fold.isVertical ||
            keyboardTop - fold.trailingPageStart >= _minPinPageExtent)) {
      // Across a fold, the brand is a cover page and the PIN sits on the
      // other page: the right one held like a book, the bottom one, where
      // the hands rest, propped up like a laptop.
      return Scaffold(
        body: DisplayFoldSpread(
          fold: fold,
          leading: _LockPage(brand: brand),
          trailing: _LockPage(controls: controls),
        ),
      );
    }

    // With the keyboard up and no room for both, the brand gives way so
    // Unlock stays in view: the number pad has no Return key. Propped up,
    // the keyboard takes the whole bottom page.
    final page = _LockPage(
      brand: brand,
      controls: controls,
      keyboardUp: mediaQuery.viewInsets.bottom > 0,
    );
    if (fold != null) {
      // Propped up, the keyboard has taken the bottom page: the PIN keeps to
      // the top one, off the crease.
      return Scaffold(
        body: DisplayFoldSpread(
          fold: fold,
          leading: page,
          trailing: const SizedBox.shrink(),
        ),
      );
    }
    return Scaffold(body: page);
  }
}

/// The least height a fold's PIN page keeps for its field and button.
const double _minPinPageExtent = 240;

/// The height the brand adds above the PIN on one page: the icon, the space
/// under it, the name, and the gap before the prompt.
const double _brandExtent = 112 + 32 + 32 + 8;

/// One page of the lock screen: its content centred at the single-page
/// width, scrolling when the page is short.
///
/// A page holding both [brand] and [controls] drops the brand when the
/// keyboard is up ([keyboardUp]) and the page is too short for both.
class _LockPage extends StatelessWidget {
  const _LockPage({
    this.brand = const <Widget>[],
    this.controls = const <Widget>[],
    this.keyboardUp = false,
  });

  final List<Widget> brand;
  final List<Widget> controls;
  final bool keyboardUp;

  @override
  Widget build(BuildContext context) => SafeArea(
    child: LayoutBuilder(
      builder: (context, constraints) {
        final showsBrand =
            !keyboardUp ||
            constraints.maxHeight >= _brandExtent + _minPinPageExtent;
        return SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: constraints.maxHeight > 48
                  ? constraints.maxHeight - 48
                  : 0,
            ),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 360),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (showsBrand) ...brand,
                    if (showsBrand && brand.isNotEmpty && controls.isNotEmpty)
                      const SizedBox(height: 8),
                    ...controls,
                  ],
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
}
