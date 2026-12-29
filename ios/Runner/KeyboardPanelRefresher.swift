import UIKit

/// Clears the blank band iOS can leave above a third-party keyboard.
///
/// UIKit can reserve space for its prediction bar after a keyboard switch
/// or when it offers to paste into an empty field. The extension sees the
/// same bounds either way, so the app hosting the field refreshes the panel.
@MainActor
final class KeyboardPanelRefresher: NSObject {
  /// Lets a keyboard switch settle, and groups the notifications it posts.
  private let delay: TimeInterval
  private let reload: @MainActor (_ refreshSelection: Bool) -> Bool
  private var pending: DispatchWorkItem?
  private var frame: CGRect?
  /// The frame the last reload started from. A reload posts frame
  /// notifications of its own, so an unchanged frame must not start another.
  private var refreshedFrame: CGRect?
  /// Recent reload times. Slows down a keyboard that answers every reload with
  /// a new size. A reload over the limit waits, so a band never stays.
  private var reloads: [Date] = []
  static let maxReloads = 6
  private let reloadWindow: TimeInterval

  init(
    delay: TimeInterval = 0.35,
    reloadWindow: TimeInterval = 10,
    reload: @escaping @MainActor (Bool) -> Bool = KeyboardPanelRefresher.reloadFirstResponder
  ) {
    self.delay = delay
    self.reloadWindow = reloadWindow
    self.reload = reload
    super.init()
    let center = NotificationCenter.default
    for name in [
      UITextInputMode.currentInputModeDidChangeNotification,
      UIApplication.didBecomeActiveNotification,
    ] {
      center.addObserver(self, selector: #selector(inputChanged), name: name, object: nil)
    }
    for name in [
      UIResponder.keyboardDidShowNotification,
      UIResponder.keyboardDidChangeFrameNotification,
    ] {
      center.addObserver(self, selector: #selector(frameChanged), name: name, object: nil)
    }
    center.addObserver(
      self, selector: #selector(keyboardHid),
      name: UIResponder.keyboardDidHideNotification, object: nil
    )
  }

  @objc private func inputChanged() {
    refreshedFrame = nil
    schedule()
  }

  @objc private func frameChanged(_ notification: Notification) {
    frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
    if frame != refreshedFrame { schedule() }
  }

  @objc private func keyboardHid() {
    pending?.cancel()
    frame = nil
    refreshedFrame = nil
  }

  private func schedule(after wait: TimeInterval? = nil) {
    pending?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, let frame = self.frame, frame != self.refreshedFrame else { return }
      let now = Date()
      self.reloads.removeAll { now.timeIntervalSince($0) >= self.reloadWindow }
      if self.reloads.count >= Self.maxReloads, let oldest = self.reloads.first {
        self.schedule(after: self.reloadWindow - now.timeIntervalSince(oldest))
        return
      }
      guard self.reload(self.refreshedFrame == nil) else { return }
      self.reloads.append(Date())
      self.refreshedFrame = frame
    }
    pending = work
    // iOS 27 decides whether to keep the Paste strip while opening the
    // keyboard. Refresh once on the next main queue turn so the field can
    // settle before the full keyboard appears. Later resizes still debounce.
    if #available(iOS 27.0, *), frame != nil, refreshedFrame == nil, wait == nil {
      DispatchQueue.main.async(execute: work)
    } else {
      DispatchQueue.main.asyncAfter(deadline: .now() + (wait ?? delay), execute: work)
    }
  }

  /// Reloads the focused text input. Returns false when there is none, or when
  /// a reload could interrupt dictation or text still being composed.
  static func reloadFirstResponder(refreshSelection: Bool) -> Bool {
    guard
      UIApplication.shared.applicationState == .active,
      let responder = UIResponder.currentFirstResponder
    else { return false }
    return reload(responder, refreshSelection: refreshSelection)
  }

  static func reload(_ responder: UIResponder, refreshSelection: Bool) -> Bool {
    guard
      let input = responder as? UITextInput,
      input.markedTextRange == nil,
      responder.textInputMode?.primaryLanguage != "dictation"
    else { return false }
    // On iOS 27 a recent copy (including an image) can leave the paste
    // suggestion strip blank. Reloading alone preserves it, even after typing
    // starts. Have UIKit recheck the current selection before the first reload
    // on presentation, activation or a keyboard switch. Later size changes
    // only need layout. This never reads the clipboard or moves the caret.
    if #available(iOS 27.0, *), refreshSelection, input.isSecureTextEntry != true,
      let delegate = input.inputDelegate
    {
      delegate.selectionWillChange(input)
      delegate.selectionDidChange(input)
    }
    responder.reloadInputViews()
    return true
  }
}

extension UIResponder {
  private weak static var foundFirstResponder: UIResponder?

  fileprivate static var currentFirstResponder: UIResponder? {
    foundFirstResponder = nil
    UIApplication.shared.sendAction(#selector(captureFirstResponder), to: nil, from: nil, for: nil)
    return foundFirstResponder
  }

  @objc private func captureFirstResponder() {
    UIResponder.foundFirstResponder = self
  }
}
