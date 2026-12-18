import Flutter
import UIKit

// The window scene's root view controller (Main.storyboard).
//
// It reports three things UIKit describes outside the engine's display
// features, over xyz.depollsoft.monkeyssh/display_features
// (PlatformDisplayFeaturesController in Dart):
// - On iPhone Duo, the fold, a division reserved region of the view.
// - On iPhone Duo, the vertical bar: the strip down one edge that holds the
//   status bar and, in native apps, the navigation and tab bar items.
// - The radius of each rounded corner of the window. With the status bar in
//   the vertical bar, iPhone Duo's safe area leaves some corners bare.
// The fold and bar APIs exist only from the iOS 27.1 SDK on, so builds with an
// older SDK compile the reader out and report none of them.
class MainFlutterViewController: FlutterViewController {
  private let displayFeaturesChannelName = "xyz.depollsoft.monkeyssh/display_features"
  private var displayFeaturesChannel: FlutterMethodChannel?
  private var reportedDisplayState: [String: Any] = [:]
  // The raw value of the hinge's latest known UIHinge.Status; nil until the
  // hinge reports one. Stored raw because a stored property cannot be gated
  // on the iOS 27.1 availability of the type.
  private var hingeStatus: Int?
  // A hidden view covering the Flutter view with corners concentric to its
  // window's, so its corner radii are the window's. UIKit resolves them only
  // while the view is in a window.
  private let cornerReader: UIView = {
    let reader = UIView()
    reader.isHidden = true
    reader.isUserInteractionEnabled = false
    return reader
  }()

  override func viewDidLoad() {
    super.viewDidLoad()
    #if canImport(UIKit, _version: 9127.0.85)
      if #available(iOS 27.1, *) {
        cornerReader.cornerConfiguration = .corners(radius: .containerConcentric())
        view.addSubview(cornerReader)
      }
    #endif
    let channel = FlutterMethodChannel(
      name: displayFeaturesChannelName,
      binaryMessenger: binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "getDisplayState", let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      let state = self.displayState()
      self.reportedDisplayState = state
      result(state)
    }
    displayFeaturesChannel = channel
    observeHinge()
  }

  // Opening, closing, and rotating the device resize the view, and the status
  // cluster grows while a Live Activity shows in it; a layout pass follows
  // each one.
  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    cornerReader.frame = view.bounds
    reportDisplayStateIfChanged()
    // Moving to the other display, the corner radii settle a pass late.
    DispatchQueue.main.async { [weak self] in
      self?.reportDisplayStateIfChanged()
    }
  }

  private func reportDisplayStateIfChanged() {
    let state = displayState()
    guard !(state as NSDictionary).isEqual(to: reportedDisplayState) else {
      return
    }
    reportedDisplayState = state
    displayFeaturesChannel?.invokeMethod("onDisplayStateChanged", arguments: state)
  }

  // Folding the device part way activates the division region without
  // resizing the view, so hinge changes trigger a report too.
  private func observeHinge() {
    #if canImport(UIKit, _version: 9127.0.85)
      if #available(iOS 27.1, *) {
        view.addInteraction(
          UIHingeInteraction { [weak self] _, update in
            guard let self else { return }
            self.hingeStatus = update.hinge.flatMap {
              $0.status == .unknown ? nil : $0.status.rawValue
            }
            self.reportDisplayStateIfChanged()
            // The division region can settle after the hinge update.
            DispatchQueue.main.async { [weak self] in
              self?.reportDisplayStateIfChanged()
            }
          }
        )
      }
    #endif
  }

  // Geometry is in the view's coordinate space, which matches Flutter's
  // logical pixels because the view fills the window.
  private func displayState() -> [String: Any] {
    #if canImport(UIKit, _version: 9127.0.85)
      if #available(iOS 27.1, *), isViewLoaded {
        var state: [String: Any] = ["features": folds(), "corners": corners()]
        if let verticalBar = verticalBar() {
          state["verticalBar"] = verticalBar
        }
        return state
      }
    #endif
    return ["features": [[String: Any]]()]
  }

  #if canImport(UIKit, _version: 9127.0.85)
    // Each fold, with UIKit's margins for interactive content included in its
    // frame. A fold divides content only while the device is part way open;
    // opened flat it is a crease that content may cross.
    @available(iOS 27.1, *)
    private func folds() -> [[String: Any]] {
      let partlyOpen = hingeStatus.map { $0 == UIHinge.Status.partiallyOpen.rawValue }
      return view.reservedRegions(kind: .division, options: .includeInactive).map { region in
        let halfOpened = region.isActive && (partlyOpen ?? true)
        return rectPayload(region.frame).merging(
          ["type": "fold", "state": halfOpened ? "halfOpened" : "flat"]
        ) { current, _ in current }
      }
    }

    // The column where a native app's bar items would sit: the bar region
    // UIKit lays out for a 44 pt control, which starts below the status
    // cluster (taller while a Live Activity shows) and ends above the home
    // indicator. Nil when the system shows no vertical bar.
    @available(iOS 27.1, *)
    private func verticalBar() -> [String: Any]? {
      let isRightToLeft = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
      let edge: UIRectEdge
      switch traitCollection.verticalBarEdge {
      case .leading:
        edge = isRightToLeft ? .right : .left
      case .trailing:
        edge = isRightToLeft ? .left : .right
      default:
        return nil
      }
      let safeArea = view.safeAreaInsets
      guard (edge == .right ? safeArea.right : safeArea.left) > 0 else {
        return nil
      }
      let insets = view.edgeInsets(for: .bar(onEdge: edge, extent: 44))
      let column = view.bounds.inset(by: insets)
      guard column.width > 0, column.height > 0 else {
        return nil
      }
      return rectPayload(column).merging(
        ["edge": edge == .right ? "right" : "left"]
      ) { current, _ in current }
    }

    // The radius of each of the window's corners, which the display rounds:
    // 55 pt all round on iPhone Duo's inner display; on the outer one 59 pt
    // on the side away from the hinge and 8 pt beside it.
    @available(iOS 27.1, *)
    private func corners() -> [String: Double] {
      [
        "topLeft": Double(cornerReader.effectiveRadius(corner: .topLeft)),
        "topRight": Double(cornerReader.effectiveRadius(corner: .topRight)),
        "bottomLeft": Double(cornerReader.effectiveRadius(corner: .bottomLeft)),
        "bottomRight": Double(cornerReader.effectiveRadius(corner: .bottomRight)),
      ]
    }
  #endif

  private func rectPayload(_ rect: CGRect) -> [String: Any] {
    [
      "left": Double(rect.minX),
      "top": Double(rect.minY),
      "width": Double(rect.width),
      "height": Double(rect.height),
    ]
  }
}
