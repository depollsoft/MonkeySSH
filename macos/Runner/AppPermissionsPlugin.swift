import Cocoa
import CoreLocation
import FlutterMacOS

/// Location permission and the Location Services settings pane for the
/// `xyz.depollsoft.monkeyssh/permissions` channel (`AppPermissionService` in
/// Dart).
///
/// Since macOS 14 CoreWLAN reports the Wi-Fi SSID only to apps the user has
/// allowed to use Location Services, and nothing asks on the app's behalf:
/// `network_info_plus` reads the SSID without requesting authorization, so it
/// gets nil until this plugin has prompted. That is the only permission macOS
/// routes through this channel; camera, microphone and notification requests
/// answer not-implemented, which Dart sees as `MissingPluginException`.
///
/// macOS shows the prompt once, so `.denied` reads as permanently denied: only
/// System Settings can change it.
final class AppPermissionsPlugin: NSObject, FlutterPlugin, CLLocationManagerDelegate {
  private static let channelName = "xyz.depollsoft.monkeyssh/permissions"

  /// Privacy & Security > Location Services. macOS has no per-app settings
  /// page, and location is the only permission macOS asks for here.
  private static let locationSettingsURL =
    "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices"

  private enum Status: String {
    case granted
    case approximate
    case denied
    case permanentlyDenied
    case restricted
  }

  private lazy var locationManager: CLLocationManager = {
    let manager = CLLocationManager()
    manager.delegate = self
    return manager
  }()

  /// Callers waiting for the user to answer the location prompt.
  private var waitingForLocation: [FlutterResult] = []

  /// Registers the channel on `registry` under its own plugin key, on the
  /// same engine as the generated plugins.
  static func register(in registry: FlutterPluginRegistry) {
    register(with: registry.registrar(forPlugin: "AppPermissionsPlugin"))
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: registrar.messenger
    )
    registrar.addMethodCallDelegate(AppPermissionsPlugin(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "request":
      switch call.arguments as? String {
      case "locationWhenInUse":
        requestLocationWhenInUse(result: result)
      case "camera", "microphone", "notifications":
        result(FlutterMethodNotImplemented)
      default:
        result(
          FlutterError(
            code: "invalid_args",
            message: "Unknown permission",
            details: call.arguments
          )
        )
      }
    case "openAppSettings":
      openLocationSettings(result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: - Location

  private func requestLocationWhenInUse(result: @escaping FlutterResult) {
    if let status = decidedLocationStatus() {
      result(status)
      return
    }
    guard hasLocationPurposeString() else {
      NSLog("Missing a location usage description in Info.plist; not prompting.")
      result(Status.denied.rawValue)
      return
    }
    // With Location Services off the request shows nothing and the status
    // never changes, so the caller would wait out its timeout. Only System
    // Settings can turn them on. Apple warns that this check can block the
    // main thread.
    DispatchQueue.global(qos: .userInitiated).async {
      let servicesEnabled = CLLocationManager.locationServicesEnabled()
      DispatchQueue.main.async { [weak self] in
        guard let self else {
          result(Status.denied.rawValue)
          return
        }
        if let status = self.decidedLocationStatus() {
          result(status)
          return
        }
        guard servicesEnabled else {
          result(Status.permanentlyDenied.rawValue)
          return
        }
        self.waitingForLocation.append(result)
        // Asking again while the prompt is up does nothing.
        self.locationManager.requestWhenInUseAuthorization()
      }
    }
  }

  /// The wire status once the user has decided, or nil while undetermined.
  private func decidedLocationStatus() -> String? {
    switch locationManager.authorizationStatus {
    case .notDetermined:
      return nil
    case .authorizedAlways, .authorizedWhenInUse:
      // Reading the Wi-Fi SSID needs precise location.
      return locationManager.accuracyAuthorization == .reducedAccuracy
        ? Status.approximate.rawValue : Status.granted.rawValue
    case .denied:
      return Status.permanentlyDenied.rawValue
    case .restricted:
      return Status.restricted.rawValue
    @unknown default:
      return Status.denied.rawValue
    }
  }

  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    // The manager reports .notDetermined once when it is created; only a
    // decided status settles the waiting callers.
    guard !waitingForLocation.isEmpty, let status = decidedLocationStatus() else {
      return
    }
    let replies = waitingForLocation
    waitingForLocation.removeAll()
    for reply in replies {
      reply(status)
    }
  }

  private func hasLocationPurposeString() -> Bool {
    ["NSLocationWhenInUseUsageDescription", "NSLocationUsageDescription"].contains {
      Bundle.main.object(forInfoDictionaryKey: $0) != nil
    }
  }

  // MARK: - Settings

  private func openLocationSettings(result: @escaping FlutterResult) {
    guard let url = URL(string: Self.locationSettingsURL) else {
      result(false)
      return
    }
    result(NSWorkspace.shared.open(url))
  }
}
