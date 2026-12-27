import 'package:flutter/foundation.dart';

/// The Developer ID package is a separate installation from the Mac App Store
/// build. Only the direct release job sets this define.
bool get isDirectMac =>
    const bool.fromEnvironment('MONKEYSSH_DIRECT_MAC') &&
    !kIsWeb &&
    defaultTargetPlatform == TargetPlatform.macOS;

/// Direct downloads obtain Pro through a paired store device.
bool get usesNearbyBilling =>
    !kIsWeb &&
    (isDirectMac ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux);
