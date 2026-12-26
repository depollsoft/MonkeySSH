import Flutter
import Security
import UIKit
import UserNotifications

@main
@MainActor
// AppDelegate owns the existing iOS channel/document bridge surface until the
// legacy bridge is split by domain.
// swiftlint:disable:next type_body_length
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let channelName = "xyz.depollsoft.monkeyssh/ssh_service"
  private let transferChannelName = "xyz.depollsoft.monkeyssh/transfer"
  private let appleDatabaseChannelName = "xyz.depollsoft.monkeyssh/apple_file_protection"
  private let keyboardVisibilityChannelName =
    "xyz.depollsoft.monkeyssh/keyboard_visibility"
  private let pushNotificationContextChannelName =
    "xyz.depollsoft.monkeyssh/push_notification_context"
  private let clipboardChannelName = "xyz.depollsoft.monkeyssh/clipboard"
  private let deliveredPushChannelName =
    "xyz.depollsoft.monkeyssh/delivered_push_notifications"
  private let maxTransferPayloadBytes = 10 * 1024 * 1024
  private var backgroundSshChannel: FlutterMethodChannel?
  private var incomingShares: IncomingShareChannel?
  private var transferChannel: FlutterMethodChannel?
  private var appleDatabaseChannel: FlutterMethodChannel?
  private var keyboardVisibilityChannel: FlutterMethodChannel?
  private var socksBrowserProxyChannel: SocksBrowserProxyChannel?
  private var pushNotificationContextChannel: FlutterMethodChannel?
  private var pairingPrivacyChannel: FlutterMethodChannel?
  private var appPrivacyChannel: FlutterMethodChannel?
  private var appSwitcherPrivacyCoverEnabled = false
  private var appSwitcherCoverViews: [ObjectIdentifier: UIView] = [:]
  private var clipboardChannel: FlutterMethodChannel?
  private var deliveredPushChannel: FlutterMethodChannel?
  /// Serial, so a delete and a later write reach the keychain in call order.
  private let pushNotificationContextQueue = DispatchQueue(
    label: "xyz.depollsoft.monkeyssh.push-notification-context",
    qos: .utility
  )
  private var keyboardVisible = false
  private let keyboardPanelRefresher = KeyboardPanelRefresher()
  private var pendingTransferPayload: String?

  /// Background task identifier used to request a brief grace period
  /// before iOS suspends the app after entering the background.
  private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
  private var sshConnectionCount = 0

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(keyboardWillShow),
      name: UIResponder.keyboardWillShowNotification,
      object: nil
    )
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(keyboardWillHide),
      name: UIResponder.keyboardWillHideNotification,
      object: nil
    )
    // FlutterAppDelegate forwards notification center callbacks to every
    // plugin that registered as an application delegate, which is how both
    // flutter_local_notifications and firebase_messaging receive taps and
    // foreground presentations. It must be the delegate before launch ends,
    // and before firebase_messaging configures itself in super, so that
    // firebase_messaging keeps this delegate instead of replacing it.
    UNUserNotificationCenter.current().delegate = self
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  // FlutterAppDelegate hands each notification callback to every registered
  // plugin, and both flutter_local_notifications and firebase_messaging call
  // the completion handler. These overrides make each handler run exactly
  // once with a fixed policy.
  //
  // Foreground policy: nothing is presented while the app is open, which is
  // how iOS behaved before the app had a notification delegate. Plugins
  // still see the notification (firebase_messaging forwards it to Dart's
  // onMessage, which decides whether to show an in-app message).
  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler:
      @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    super.userNotificationCenter(center, willPresent: notification) { _ in }
    completionHandler([])
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    var completed = false
    let completeOnce = {
      if !completed {
        completed = true
        completionHandler()
      }
    }
    super.userNotificationCenter(center, didReceive: response) { completeOnce() }
    // Both plugins answer synchronously; this covers a notification neither
    // of them claims.
    completeOnce()
  }

  // Handles silent window-close `clear` pushes natively in Swift so delivered
  // notifications are removed even while the app is suspended in the
  // background, without starting a Dart isolate. When active in the
  // foreground, also forwards to Flutter so in-app snackbars dismiss too.
  override func application(
    _ application: UIApplication,
    didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
  ) {
    guard
      (userInfo["k"] as? String) == "clear",
      let clearPayload = userInfo["p"] as? String
    else {
      super.application(
        application,
        didReceiveRemoteNotification: userInfo,
        fetchCompletionHandler: completionHandler
      )
      return
    }
    if application.applicationState == .active {
      super.application(
        application,
        didReceiveRemoteNotification: userInfo,
        fetchCompletionHandler: { _ in }
      )
    }
    guard let accessGroup = PushNotificationContextKeychain.accessGroup() else {
      completionHandler(.noData)
      return
    }
    let queue = pushNotificationContextQueue
    queue.async {
      guard
        let stored = PushNotificationContextKeychain.read(accessGroup: accessGroup),
        let context = PushNotificationContext(json: stored)
      else {
        DispatchQueue.main.async { completionHandler(.noData) }
        return
      }
      func finish(removed: Bool) {
        Task { @MainActor in
          var changed = removed
          if #available(iOS 16.1, *) {
            let cleared = await ConnectionStatusLiveActivityManager.shared.clearEvent(
              clearPayload, context: context
            )
            changed = changed || cleared
          }
          completionHandler(changed ? .newData : .noData)
        }
      }
      let center = UNUserNotificationCenter.current()
      func toCandidates(_ notifications: [UNNotification]) -> [DeliveredNotificationCandidate] {
        notifications.map { notification in
          let request = notification.request
          let info = request.content.userInfo
          let pushPayload =
            request.trigger is UNPushNotificationTrigger ? (info["p"] as? String) : nil
          let localPayload = pushPayload == nil ? (info["payload"] as? String) : nil
          return DeliveredNotificationCandidate(
            id: request.identifier,
            pushPayload: pushPayload,
            localPayload: localPayload
          )
        }
      }
      center.getDeliveredNotifications { notifications in
        let candidates = toCandidates(notifications)
        let ids = Set(
          PushNotificationClear.matchingIdentifiers(
            clearPayload: clearPayload,
            context: context,
            delivered: candidates
          )
        )
        guard !ids.isEmpty else {
          finish(removed: false)
          return
        }
        var expected: [String: DeliveredNotificationCandidate] = [:]
        for candidate in candidates where ids.contains(candidate.id) {
          expected[candidate.id] = candidate
        }
        // Revalidate immediately before removal so a newer push that replaced
        // the same identifier while payloads were opened stays.
        center.getDeliveredNotifications { latest in
          let confirmed = PushNotificationClear.confirmedIdentifiers(
            expected: expected,
            current: toCandidates(latest)
          )
          if !confirmed.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: confirmed)
          }
          finish(removed: !confirmed.isEmpty)
        }
      }
    }
  }

  // Under the UIScene lifecycle the storyboard's FlutterViewController creates
  // the engine when the window scene connects, after launch has finished, so
  // plugins and channels register here instead of in didFinishLaunching.
  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    let registry = engineBridge.pluginRegistry
    GeneratedPluginRegistrant.register(with: registry)
    AppPermissionsPlugin.register(in: registry)
    guard let registrar = registry.registrar(forPlugin: "AppDelegateBridge") else {
      NSLog("Failed to configure AppDelegate method channels.")
      return
    }
    setupBackgroundSshChannel(with: registrar)
    setupTransferChannel(with: registrar)
    incomingShares = IncomingShareChannel(registrar)
    setupAppleDatabaseChannel(with: registrar)
    setupKeyboardVisibilityChannel(with: registrar)
    setupClipboardChannel(with: registrar)
    setupPairingPrivacy(with: registrar)
    setupAppPrivacyChannel(with: registrar)
    socksBrowserProxyChannel = SocksBrowserProxyChannel.register(with: registrar)
    setupPushNotificationContextChannel(with: registrar)
    setupDeliveredPushChannel(with: registrar)
    registrar.addSceneDelegate(self)
  }

  private func setupKeyboardVisibilityChannel(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: keyboardVisibilityChannelName,
      binaryMessenger: registrar.messenger()
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "getVisibility" else {
        result(FlutterMethodNotImplemented)
        return
      }
      result(self?.keyboardVisible ?? false)
    }
    keyboardVisibilityChannel = channel
  }

  // Lets the kitty clipboard protocol list an image without reading it:
  // hasImages, unlike reading the image, never shows the paste prompt. It
  // looks at every pasteboard item, so the image is read from any item too
  // (UIPasteboard.image reads only the first).
  private func setupClipboardChannel(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: clipboardChannelName,
      binaryMessenger: registrar.messenger()
    )
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "hasImages":
        result(UIPasteboard.general.hasImages)
      case "imagePng":
        let png = UIPasteboard.general.images?.first?.pngData()
        result(png.map { FlutterStandardTypedData(bytes: $0) })
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    clipboardChannel = channel
  }

  // Shares the push device key and host labels with the notification service
  // extension through PushNotificationContextKeychain.
  private func setupPushNotificationContextChannel(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: pushNotificationContextChannelName,
      binaryMessenger: registrar.messenger()
    )
    let queue = pushNotificationContextQueue
    channel.setMethodCallHandler { call, result in
      let data: Data?
      switch call.method {
      case "write":
        guard
          let arguments = call.arguments as? [String: Any],
          let json = arguments["json"] as? String
        else {
          result(
            FlutterError(
              code: "invalid_args",
              message: "Missing push notification context",
              details: nil
            )
          )
          return
        }
        data = Data(json.utf8)
      case "delete":
        data = nil
      default:
        result(FlutterMethodNotImplemented)
        return
      }
      guard let accessGroup = PushNotificationContextKeychain.accessGroup() else {
        result(
          FlutterError(
            code: "unavailable",
            message: "This build has no push keychain access group",
            details: nil
          )
        )
        return
      }
      queue.async {
        let status = data.map {
          PushNotificationContextKeychain.write($0, accessGroup: accessGroup)
        } ?? PushNotificationContextKeychain.delete(accessGroup: accessGroup)
        DispatchQueue.main.async {
          if status == errSecSuccess {
            result(true)
          } else {
            result(
              FlutterError(
                code: "keychain_error",
                message: "Push notification context keychain update failed",
                details: Int(status)
              )
            )
          }
        }
      }
    }
    pushNotificationContextChannel = channel
  }

  // Lists and removes the pushes in Notification Center, so the app can take
  // away one whose window or chat the user has opened without tapping it.
  // iOS shows a push itself under its collapse id; `userInfo["p"]` is the
  // encrypted payload, which Dart opens to learn what the push was about.
  // A removal names the payload too: a newer push with the same collapse id
  // may have replaced the listed one, and that one may be about another chat.
  private func setupDeliveredPushChannel(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: deliveredPushChannelName,
      binaryMessenger: registrar.messenger()
    )
    channel.setMethodCallHandler { call, result in
      let center = UNUserNotificationCenter.current()
      switch call.method {
      case "list":
        center.getDeliveredNotifications { notifications in
          let pushes: [[String: String]] = notifications.compactMap { notification in
            let request = notification.request
            guard
              request.trigger is UNPushNotificationTrigger,
              let payload = request.content.userInfo["p"] as? String
            else {
              return nil
            }
            return ["id": request.identifier, "p": payload]
          }
          DispatchQueue.main.async { result(pushes) }
        }
      case "remove":
        guard
          let arguments = call.arguments as? [String: Any],
          let pushes = arguments["pushes"] as? [[String: String]]
        else {
          result(
            FlutterError(
              code: "invalid_args",
              message: "Missing notifications",
              details: nil
            )
          )
          return
        }
        var payloads: [String: String] = [:]
        for push in pushes {
          if let id = push["id"], let payload = push["p"] {
            payloads[id] = payload
          }
        }
        center.getDeliveredNotifications { notifications in
          let ids = notifications.compactMap { notification -> String? in
            let request = notification.request
            guard
              let expected = payloads[request.identifier],
              request.content.userInfo["p"] as? String == expected
            else {
              return nil
            }
            return request.identifier
          }
          center.removeDeliveredNotifications(withIdentifiers: ids)
          DispatchQueue.main.async { result(ids) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    deliveredPushChannel = channel
  }

  @objc private func keyboardWillShow(_ notification: Notification) {
    updateKeyboardVisibility(true)
  }

  @objc private func keyboardWillHide(_ notification: Notification) {
    updateKeyboardVisibility(false)
  }

  private func updateKeyboardVisibility(_ visible: Bool) {
    guard visible != keyboardVisible else { return }
    keyboardVisible = visible
    keyboardVisibilityChannel?.invokeMethod(
      "onVisibilityChanged",
      arguments: visible
    )
  }

  private func setupBackgroundSshChannel(with registrar: FlutterPluginRegistrar) {
    backgroundSshChannel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger()
    )
    backgroundSshChannel?.setMethodCallHandler(handleBackgroundSshMethodCall)
    NSLog("Configured SSH background method channel.")
  }

  private func setupTransferChannel(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: transferChannelName,
      binaryMessenger: registrar.messenger()
    )
    transferChannel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(nil)
        return
      }
      switch call.method {
      case "consumeIncomingTransferPayload":
        result(self.pendingTransferPayload)
        self.pendingTransferPayload = nil
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    notifyIncomingTransferPayload()
  }

  private func setupAppleDatabaseChannel(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: appleDatabaseChannelName,
      binaryMessenger: registrar.messenger()
    )
    appleDatabaseChannel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(nil)
        return
      }
      switch call.method {
      case "applyDatabaseFilePolicy":
        self.handleAppleDatabaseMethodCall(call, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func handleBackgroundSshMethodCall(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    switch call.method {
    case "setLiveActivityPush":
      if #available(iOS 16.1, *) {
        let enabled = (call.arguments as? [String: Any])?["enabled"] as? Bool ?? false
        let manager = ConnectionStatusLiveActivityManager.shared
        manager.tokenChanged = { [weak self] token in
          self?.backgroundSshChannel?.invokeMethod("onLiveActivityToken", arguments: token)
        }
        manager.setPushEnabled(enabled)
      }
      result(nil)
    case "updateStatus":
      guard
        let arguments = call.arguments as? [String: Any],
        let connectionCount = arguments["connectionCount"] as? Int,
        let connectedCount = arguments["connectedCount"] as? Int
      else {
        result(
          FlutterError(
            code: "invalid_args",
            message: "Missing live activity status arguments",
            details: nil
          )
        )
        return
      }

      NSLog(
        "Received SSH background status update: %d total, %d connected.",
        connectionCount,
        connectedCount
      )
      setSshConnectionCount(connectionCount)
      if #available(iOS 16.1, *) {
        ConnectionStatusLiveActivityManager.shared.updateStatus(
          connectionCount: connectionCount,
          connectedCount: connectedCount,
          workingCount: arguments["workingCount"] as? Int ?? 0,
          waitingCount: arguments["waitingCount"] as? Int ?? 0
        )
      }
      result(nil)
    case "setForegroundState":
      guard
        let arguments = call.arguments as? [String: Any],
        let isForeground = arguments["isForeground"] as? Bool
      else {
        result(
          FlutterError(
            code: "invalid_args",
            message: "Missing foreground state argument",
            details: nil
          )
        )
        return
      }

      NSLog("Received SSH app foreground state update: %@.", isForeground.description)
      if #available(iOS 16.1, *) {
        ConnectionStatusLiveActivityManager.shared.setForegroundState(
          isForeground: isForeground
        )
      }
      result(nil)
    case "stopService":
      NSLog("Received SSH background stop request.")
      setSshConnectionCount(0)
      if #available(iOS 16.1, *) {
        ConnectionStatusLiveActivityManager.shared.stop()
      }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func handleAppleDatabaseMethodCall(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard
      let arguments = call.arguments as? [String: Any],
      let databaseDirectoryPath = arguments["databaseDirectoryPath"] as? String,
      let databasePath = arguments["databasePath"] as? String,
      let companionPaths = arguments["companionPaths"] as? [String]
    else {
      result(
        FlutterError(
          code: "invalid_args",
          message: "Missing Apple database file policy arguments",
          details: nil
        )
      )
      return
    }

    let applyFileProtection =
      arguments["applyFileProtection"] as? Bool ?? true

    do {
      try applyAppleDatabaseFilePolicy(
        databaseDirectoryPath: databaseDirectoryPath,
        databasePath: databasePath,
        companionPaths: companionPaths,
        applyFileProtection: applyFileProtection
      )
      result(nil)
    } catch {
      result(
        FlutterError(
          code: "file_policy_error",
          message: "Failed to apply Apple database file policy",
          details: error.localizedDescription
        )
      )
    }
  }

  private func handleTransferFile(url: URL) -> Bool {
    guard url.pathExtension.lowercased() == "monkeysshx" else {
      return false
    }
    let accessedSecurityScopedResource = url.startAccessingSecurityScopedResource()
    defer {
      if accessedSecurityScopedResource {
        url.stopAccessingSecurityScopedResource()
      }
    }
    do {
      pendingTransferPayload = try readTransferPayload(from: url)
      notifyIncomingTransferPayload()
      return true
    } catch {
      pendingTransferPayload = nil
      return false
    }
  }

  private func readTransferPayload(from url: URL) throws -> String {
    let fileSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
    if let fileSize, fileSize > maxTransferPayloadBytes {
      throw NSError(domain: "MonkeySSHTransfer", code: 1)
    }
    let data = try Data(contentsOf: url, options: [.mappedIfSafe])
    if data.count > maxTransferPayloadBytes {
      throw NSError(domain: "MonkeySSHTransfer", code: 1)
    }
    guard let payload = String(data: data, encoding: .utf8) else {
      throw NSError(domain: "MonkeySSHTransfer", code: 2)
    }
    return payload
  }

  private func notifyIncomingTransferPayload() {
    guard let payload = pendingTransferPayload else {
      return
    }
    transferChannel?.invokeMethod("onIncomingTransferPayload", arguments: payload)
  }

  private func applyAppleDatabaseFilePolicy(
    databaseDirectoryPath: String,
    databasePath: String,
    companionPaths: [String],
    applyFileProtection: Bool
  ) throws {
    let validatedPaths = try validatedDatabaseFilePolicyPaths(
      databaseDirectoryPath: databaseDirectoryPath,
      databasePath: databasePath,
      companionPaths: companionPaths
    )

    try excludeFromBackup(path: validatedPaths.databaseDirectoryPath)
    if applyFileProtection {
      try applyFileProtectionClass(path: validatedPaths.databaseDirectoryPath)
    }

    for path in [validatedPaths.databasePath] + validatedPaths.companionPaths {
      guard FileManager.default.fileExists(atPath: path) else {
        continue
      }
      try excludeFromBackup(path: path)
      if applyFileProtection {
        try applyFileProtectionClass(path: path)
      }
    }
  }

  private func validatedDatabaseFilePolicyPaths(
    databaseDirectoryPath: String,
    databasePath: String,
    companionPaths: [String]
  ) throws -> (databaseDirectoryPath: String, databasePath: String, companionPaths: [String]) {
    func canonicalURL(for path: String) -> URL {
      URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
    }

    let baseURL = canonicalURL(for: databaseDirectoryPath)
    let basePath = baseURL.path.hasSuffix("/") ? baseURL.path : baseURL.path + "/"

    func validatedPath(_ path: String, kind: String) throws -> String {
      let canonicalPath = canonicalURL(for: path).path
      if canonicalPath == baseURL.path || canonicalPath.hasPrefix(basePath) {
        return canonicalPath
      }

      throw NSError(
        domain: "AppleDatabaseFilePolicy",
        code: 1,
        userInfo: [
          NSLocalizedDescriptionKey:
            "\(kind) path is outside the database directory: \(path)"
        ]
      )
    }

    return (
      databaseDirectoryPath: baseURL.path,
      databasePath: try validatedPath(databasePath, kind: "Database"),
      companionPaths: try companionPaths.map { path in
        try validatedPath(path, kind: "Companion")
      }
    )
  }

  private func excludeFromBackup(path: String) throws {
    var url = URL(fileURLWithPath: path)
    var resourceValues = URLResourceValues()
    resourceValues.isExcludedFromBackup = true
    try url.setResourceValues(resourceValues)
  }

  private func applyFileProtectionClass(path: String) throws {
    try FileManager.default.setAttributes(
      [
        .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
      ],
      ofItemAtPath: path
    )
  }
}

// Scene callbacks forwarded by FlutterSceneDelegate. Once the app adopts
// scenes, UIKit stops calling the application-level open-URL and
// background/foreground delegate methods.
extension AppDelegate: FlutterSceneLifeCycleDelegate {
  func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions?
  ) -> Bool {
    // A transfer package opened while the app was not running arrives here.
    guard let connectionOptions else {
      return false
    }
    return handleTransferFiles(connectionOptions.urlContexts)
  }

  func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) -> Bool {
    handleTransferFiles(URLContexts)
  }

  func sceneDidEnterBackground(_ scene: UIScene) {
    if #available(iOS 16.1, *) {
      ConnectionStatusLiveActivityManager.shared.setForegroundState(
        isForeground: false
      )
    }

    // Request a brief amount of extra execution time so the Dart isolate can
    // flush any in-flight SSH keepalive traffic before iOS suspends the app.
    // The Live Activity remains a status surface only; it does not extend
    // background execution beyond this short grace period. Without a
    // connection there is nothing to flush, and iOS may suspend at once.
    guard sshConnectionCount > 0, backgroundTaskId == .invalid else { return }
    backgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "SSHKeepAlive") {
      // Expiration handler — clean up when time runs out.
      self.endSshBackgroundTask()
    }
  }

  private func setSshConnectionCount(_ count: Int) {
    sshConnectionCount = count
    if count == 0 {
      endSshBackgroundTask()
    }
  }

  private func endSshBackgroundTask() {
    guard backgroundTaskId != .invalid else { return }
    UIApplication.shared.endBackgroundTask(backgroundTaskId)
    backgroundTaskId = .invalid
  }

  func sceneWillEnterForeground(_ scene: UIScene) {
    incomingShares?.prune()
    if #available(iOS 16.1, *) {
      ConnectionStatusLiveActivityManager.shared.setForegroundState(
        isForeground: true
      )
    }

    // End the background task when returning to the foreground.
    endSshBackgroundTask()
  }

  private func handleTransferFiles(_ urlContexts: Set<UIOpenURLContext>) -> Bool {
    var handled = false
    for context in urlContexts where handleTransferFile(url: context.url) {
      handled = true
    }
    return handled
  }
}

// UIKit reports recording and mirroring. A still screenshot has no
// equivalent pre-capture callback on iOS.
extension AppDelegate {
  private func setupPairingPrivacy(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "xyz.depollsoft.monkeyssh/pairing_privacy",
      binaryMessenger: registrar.messenger()
    )
    pairingPrivacyChannel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "protect", let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      let center = NotificationCenter.default
      center.removeObserver(self, name: UIScreen.capturedDidChangeNotification, object: nil)
      if call.arguments as? Bool == true {
        center.addObserver(
          self,
          selector: #selector(self.pairingCaptureChanged),
          name: UIScreen.capturedDidChangeNotification,
          object: nil
        )
      }
      result(!self.pairingScreenCaptured)
    }
  }

  private var pairingScreenCaptured: Bool {
    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.contains { scene in
      if #available(iOS 17.0, *) {
        return scene.traitCollection.sceneCaptureState == .active
      }
      return scene.screen.isCaptured
    }
  }

  @objc private func pairingCaptureChanged() {
    pairingPrivacyChannel?.invokeMethod("canDisplay", arguments: !pairingScreenCaptured)
  }
}

// Covers active windows with an opaque system-background view when the user
// enables app-switcher privacy protection (defaulting on with app lock).
extension AppDelegate {
  private func setupAppPrivacyChannel(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "xyz.depollsoft.monkeyssh/app_privacy",
      binaryMessenger: registrar.messenger()
    )
    appPrivacyChannel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "setAppSwitcherCoverEnabled", let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.updateAppSwitcherPrivacyCover(enabled: call.arguments as? Bool == true)
      result(true)
    }
  }

  private func updateAppSwitcherPrivacyCover(enabled: Bool) {
    appSwitcherPrivacyCoverEnabled = enabled
    let center = NotificationCenter.default
    center.removeObserver(self, name: UIScene.willDeactivateNotification, object: nil)
    center.removeObserver(self, name: UIScene.didEnterBackgroundNotification, object: nil)
    center.removeObserver(self, name: UIScene.didActivateNotification, object: nil)
    center.removeObserver(self, name: UIScene.didDisconnectNotification, object: nil)

    guard enabled else {
      removeAllAppSwitcherCovers()
      return
    }

    center.addObserver(
      self,
      selector: #selector(self.appPrivacySceneWillDeactivate(_:)),
      name: UIScene.willDeactivateNotification,
      object: nil
    )
    center.addObserver(
      self,
      selector: #selector(self.appPrivacySceneWillDeactivate(_:)),
      name: UIScene.didEnterBackgroundNotification,
      object: nil
    )
    center.addObserver(
      self,
      selector: #selector(self.appPrivacySceneDidActivate(_:)),
      name: UIScene.didActivateNotification,
      object: nil
    )
    center.addObserver(
      self,
      selector: #selector(self.appPrivacySceneDidActivate(_:)),
      name: UIScene.didDisconnectNotification,
      object: nil
    )

    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene else { continue }
      if windowScene.activationState != .foregroundActive {
        showAppSwitcherCover(in: windowScene)
      }
    }
  }

  @objc private func appPrivacySceneWillDeactivate(_ notification: Notification) {
    guard
      appSwitcherPrivacyCoverEnabled,
      let windowScene = notification.object as? UIWindowScene
    else {
      return
    }
    showAppSwitcherCover(in: windowScene)
  }

  @objc private func appPrivacySceneDidActivate(_ notification: Notification) {
    if let windowScene = notification.object as? UIWindowScene {
      removeAppSwitcherCover(in: windowScene)
    } else {
      removeAllAppSwitcherCovers()
    }
  }

  private func showAppSwitcherCover(in windowScene: UIWindowScene) {
    for window in windowScene.windows where !window.isHidden {
      let key = ObjectIdentifier(window)
      if let existing = appSwitcherCoverViews[key] {
        existing.frame = window.bounds
        window.bringSubviewToFront(existing)
        continue
      }
      let cover = makeAppSwitcherCoverView(frame: window.bounds)
      window.addSubview(cover)
      appSwitcherCoverViews[key] = cover
    }
  }

  private func removeAppSwitcherCover(in windowScene: UIWindowScene) {
    for window in windowScene.windows {
      let key = ObjectIdentifier(window)
      appSwitcherCoverViews.removeValue(forKey: key)?.removeFromSuperview()
    }
  }

  private func removeAllAppSwitcherCovers() {
    for cover in appSwitcherCoverViews.values {
      cover.removeFromSuperview()
    }
    appSwitcherCoverViews.removeAll()
  }

  private func makeAppSwitcherCoverView(frame: CGRect) -> UIView {
    let cover = UIView(frame: frame)
    cover.backgroundColor = .systemBackground
    cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    cover.isAccessibilityElement = false
    cover.accessibilityElementsHidden = true

    let symbolConfig = UIImage.SymbolConfiguration(pointSize: 44, weight: .regular)
    let iconView = UIImageView(
      image: UIImage(systemName: "lock.shield", withConfiguration: symbolConfig)
    )
    iconView.tintColor = .secondaryLabel
    iconView.translatesAutoresizingMaskIntoConstraints = false
    cover.addSubview(iconView)
    NSLayoutConstraint.activate([
      iconView.centerXAnchor.constraint(equalTo: cover.centerXAnchor),
      iconView.centerYAnchor.constraint(equalTo: cover.centerYAnchor),
    ])
    return cover
  }
}
