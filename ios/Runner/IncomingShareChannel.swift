import notify
import Flutter
import Foundation

final class IncomingShareChannel {
  private let channel: FlutterMethodChannel
  private let worker = DispatchQueue(label: "xyz.depollsoft.monkeyssh.incoming-share")
  private var token = NOTIFY_TOKEN_INVALID

  init(_ registrar: FlutterPluginRegistrar) {
    channel = FlutterMethodChannel(
      name: "xyz.depollsoft.monkeyssh/incoming_share", binaryMessenger: registrar.messenger()
    )
    // A content-free wakeup for an already visible app (e.g. iPad multitasking).
    // Cold launch and resume always pull too, so no notification is required.
    if let group = Bundle.main.object(forInfoDictionaryKey: "MonkeySSHShareGroup") as? String {
      notify_register_dispatch(group, &token, .main) { [weak self] _ in
        self?.channel.invokeMethod("available", arguments: nil)
      }
    }
    prune()
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "take" else {
        result(FlutterMethodNotImplemented)
        return
      }
      self?.worker.async {
        do {
          guard let (item, remainingMs) = try ShareInbox.shared().take() else {
            DispatchQueue.main.async { result(nil) }
            return
          }
          var payload: [String: Any] = ["remainingMs": remainingMs]
          payload["text"] = item.text
          payload["name"] = item.name
          payload["mime"] = item.mime
          if let bytes = item.bytes { payload["bytes"] = FlutterStandardTypedData(bytes: bytes) }
          DispatchQueue.main.async { [payload] in result(payload) }
        } catch ShareError.unavailable {
          DispatchQueue.main.async { result(nil) }
        } catch {
          DispatchQueue.main.async { result(FlutterError(code: "share", message: nil, details: nil)) }
        }
      }
    }
  }

  func prune() {
    worker.async { try? ShareInbox.shared().prune() }
  }

  deinit {
    if notify_is_valid_token(token) { notify_cancel(token) }
  }
}
