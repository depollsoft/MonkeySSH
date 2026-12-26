import 'dart:async';

/// Runs [body] in its own error zone and returns the errors nobody caught.
///
/// An error cannot leave its zone through a future: a failed `expect` in
/// [body] would only leave the test waiting until it times out. It is carried
/// out as a value and thrown again here.
Future<List<Object>> collectUncaughtErrors(Future<void> Function() body) async {
  final uncaught = <Object>[];
  final failure = await runZonedGuarded<Future<AsyncError?>>(() async {
    try {
      await body();
      return null;
    } on Object catch (error, stackTrace) {
      return AsyncError(error, stackTrace);
    }
  }, (error, _) => uncaught.add(error));
  if (failure != null) {
    Error.throwWithStackTrace(failure.error, failure.stackTrace);
  }
  return uncaught;
}
