import UIKit

/// Clears the blank band iOS can leave above a third-party keyboard.
///
/// UIKit draws Apple's prediction bar in this app's process, above the
/// keyboard. After a switch away from Apple's keyboard, including the brief
/// fallback while a keyboard extension updates, UIKit can keep the bar's space
/// (or the empty bar) over the new keyboard. The extension can neither see nor
/// remove it, but `reloadInputViews()` here makes UIKit lay the panel out
/// again.
@MainActor
final class KeyboardPanelRefresher: NSObject {
  /// Lets a keyboard switch settle, and groups the notifications it posts.
  private let delay: TimeInterval
  private let reload: @MainActor () -> Bool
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
    reload: @escaping @MainActor () -> Bool = KeyboardPanelRefresher.reloadFirstResponder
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
      guard self.reload() else { return }
      self.reloads.append(Date())
      self.refreshedFrame = frame
    }
    pending = work
    DispatchQueue.main.asyncAfter(deadline: .now() + (wait ?? delay), execute: work)
  }

  /// Reloads the focused text input. Returns false when there is none, or when
  /// a reload could interrupt dictation or text still being composed.
  static func reloadFirstResponder() -> Bool {
    guard
      UIApplication.shared.applicationState == .active,
      let responder = UIResponder.currentFirstResponder,
      let input = responder as? UITextInput,
      input.markedTextRange == nil,
      responder.textInputMode?.primaryLanguage != "dictation"
    else { return false }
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
