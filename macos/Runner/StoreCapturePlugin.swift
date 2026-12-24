#if DEBUG
  import Cocoa
  import FlutterMacOS
  import WebKit

  /// Lets `tool/store_screenshot_app.dart` size the window and read its web
  /// pages. Flutter can draw everything else into a picture by itself, at any
  /// scale and behind a locked screen, but not the views of other frameworks.
  /// Release builds leave this out.
  final class StoreCapturePlugin: NSObject {
    static func register(in controller: FlutterViewController) {
      let channel = FlutterMethodChannel(
        name: "xyz.depollsoft.monkeyssh/store_capture",
        binaryMessenger: controller.engine.binaryMessenger
      )
      channel.setMethodCallHandler { [weak controller] call, result in
        guard let view = controller?.view, let window = view.window else {
          result(FlutterError(code: "no_window", message: "The app has no window", details: nil))
          return
        }
        let arguments = call.arguments as? [String: Double] ?? [:]
        switch call.method {
        case "resize":
          window.setContentSize(NSSize(width: arguments["width"] ?? 0, height: arguments["height"] ?? 0))
          result(nil)
        case "webPages":
          webPages(in: view, scale: arguments["scale"] ?? 1, result: result)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }

    /// Answers with a picture of every web page in the window and where it is,
    /// in points from the top left.
    private static func webPages(in view: NSView, scale: Double, result: @escaping FlutterResult) {
      let pages = descendants(of: view).compactMap { $0 as? WKWebView }.filter { !$0.isHiddenOrHasHiddenAncestor }
      var pictures: [[String: Any]] = []
      func next(_ index: Int) {
        guard index < pages.count else { return result(pictures) }
        let page = pages[index]
        let frame = page.convert(page.bounds, to: view)
        let configuration = WKSnapshotConfiguration()
        // In points, which are pixels of the picture on a display of scale 1.
        configuration.snapshotWidth = NSNumber(
          value: page.bounds.width * scale / (view.window?.backingScaleFactor ?? 1))
        page.takeSnapshot(with: configuration) { image, error in
          guard let tiff = image?.tiffRepresentation,
            let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
          else {
            return result(FlutterError(code: "no_page", message: error?.localizedDescription, details: nil))
          }
          pictures.append([
            "x": frame.minX, "y": view.isFlipped ? frame.minY : view.bounds.height - frame.maxY,
            "width": frame.width, "height": frame.height, "png": FlutterStandardTypedData(bytes: png),
          ])
          next(index + 1)
        }
      }
      next(0)
    }

    private static func descendants(of view: NSView) -> [NSView] {
      view.subviews.flatMap { [$0] + descendants(of: $0) }
    }
  }
#endif
