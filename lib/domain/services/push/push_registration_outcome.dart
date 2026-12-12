/// The attempt that produced a push registration outcome.
enum PushRegistrationPhase {
  /// A user asked to enable push.
  optIn,

  /// An existing ticket needs replacement.
  renewal,

  /// A previous renewal failed.
  retry,
}

/// Fixed diagnostic categories for an Android push registration attempt.
/// No SDK strings or server response data reach analytics.
enum PushRegistrationOutcome {
  /// An attested ticket was saved.
  success,

  /// FCM did not supply a registration.
  fcmUnavailable,

  /// FCM did not deliver its callback in time.
  fcmTimeout,

  /// Play Integrity rejected the Cloud project number.
  playProject,

  /// The Play Store or Play services are missing or outdated.
  playUnavailable,

  /// Play Integrity reported a network failure.
  playNetwork,

  /// Another Play Integrity API error occurred before token exchange.
  playIntegrity,

  /// App Check explicitly reported failed attestation with HTTP 403.
  appCheckAttestation403,

  /// App Check reported HTTP 403 without a specific attestation failure.
  appCheckForbidden,

  /// App Check or Play Integrity throttled the request.
  throttled,

  /// App Check failed without a more specific signal.
  appCheckFailed,

  /// The registration function rejected the request as unauthorized.
  callableAuth,

  /// The registration function returned a server error.
  callableServer,

  /// The registration function returned another non-success status.
  callableRejected,

  /// The registration function returned an invalid ticket response.
  callableInvalid,

  /// The registration request timed out or failed in transit.
  callableTransport,

  /// An unclassified setup or storage failure.
  other,
}
