/// Whether the app runs under `scripts/generate_store_screenshots.py` or
/// `scripts/generate_store_demo_videos.py`.
///
/// Those captures show a seeded workspace with neutral names, but they log in
/// to the capture machine itself, whose account, address and executable paths
/// must stay out of store media.
const isStoreCapture = bool.fromEnvironment(
  'STORE_SCREENSHOT_REDACT_IDENTITIES',
);

/// The login to show for a host. Store captures show the demo host's in place
/// of the capture machine's own.
({String username, String hostname, int port}) displayHostEndpoint({
  required String username,
  required String hostname,
  required int port,
}) {
  // The addresses at which the iOS simulator and the Android emulator reach
  // the capture machine.
  if (isStoreCapture && (hostname == '127.0.0.1' || hostname == '10.0.2.2')) {
    return (username: 'dev', hostname: 'mac-studio.local', port: 22);
  }
  return (username: username, hostname: hostname, port: port);
}
