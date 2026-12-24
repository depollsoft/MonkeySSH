import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.minSize = NSSize(width: 480, height: 400)

    RegisterGeneratedPlugins(registry: flutterViewController)
    AppPermissionsPlugin.register(in: flutterViewController)
    #if DEBUG
      StoreCapturePlugin.register(in: flutterViewController)
    #endif
    if let appDelegate = NSApplication.shared.delegate as? AppDelegate {
      appDelegate.setupFlutterMethodChannels(with: flutterViewController)
    }

    super.awakeFromNib()
  }
}
