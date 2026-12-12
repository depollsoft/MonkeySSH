import notify
import UIKit
import UniformTypeIdentifiers

/// The extension knows neither the user's lock state nor any destinations.
final class ShareViewController: UIViewController {
  private let message = UILabel()
  private let save = UIButton(type: .system)
  private let cancel = UIButton(type: .system)
  private var loading: Progress?
  private var cancelled = false

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    let title = UILabel()
    title.font = .preferredFont(forTextStyle: .headline)
    title.text = "Share with MonkeySSH"
    message.text = "Save on this device, then open MonkeySSH within an hour to choose a destination. Nothing is sent automatically."
    message.numberOfLines = 0
    message.textAlignment = .center
    save.configuration = .filled()
    save.setTitle("Save for MonkeySSH", for: .normal)
    save.addTarget(self, action: #selector(saveShare), for: .touchUpInside)
    cancel.setTitle("Cancel", for: .normal)
    cancel.addTarget(self, action: #selector(cancelShare), for: .touchUpInside)
    let stack = UIStackView(arrangedSubviews: [title, message, save, cancel])
    stack.axis = .vertical
    stack.spacing = 16
    stack.alignment = .center
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
      stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor)
    ])
  }

  @objc private func cancelShare() {
    cancelled = true
    loading?.cancel()
    extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
  }

  @objc private func saveShare() {
    save.isEnabled = false
    let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
    let providers = items.flatMap { $0.attachments ?? [] }
    guard providers.count == 1, let provider = providers.first else {
      message.text = "Share one item at a time."
      return
    }
    let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
    let file = types.contains { $0.conforms(to: .fileURL) }
    if !file && types.contains(where: { $0.conforms(to: .url) }) {
      loading = provider.loadObject(ofClass: NSURL.self) { [weak self] value, _ in
        let url = value as? URL
        self?.finish(url.flatMap { $0.isFileURL ? nil : try? SharedItem(text: $0.absoluteString) })
      }
    } else if !file && types.contains(where: { $0.conforms(to: .plainText) }) {
      loading = provider.loadObject(ofClass: NSString.self) { [weak self] value, _ in
        self?.finish((value as? String).flatMap { try? SharedItem(text: $0) })
      }
    } else if let type = types.first(where: { $0.conforms(to: .data) && !$0.conforms(to: .url) })
      ?? (file ? .fileURL : nil) {
      var suggested = provider.suggestedName
      if let original = suggested, !original.isEmpty, !original.contains("."),
        let suffix = type.preferredFilenameExtension {
        suggested = original + "." + suffix
      }
      let name = suggested
      loading = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { [weak self] url, _ in
        // The provider revokes this temporary file when this callback returns.
        self?.finish(url.flatMap {
          try? SharedItem(file: $0, suggestedName: name, mimeType: type.preferredMIMEType)
        })
      }
    } else {
      finish(nil)
    }
  }

  nonisolated private func finish(_ item: SharedItem?) {
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.cancelled else { return }
      guard let item else {
        self.message.text = "Couldn’t read this item. Share one file up to 10 MB or text up to 64 KB."
        return
      }
      self.cancel.isEnabled = false
      self.isModalInPresentation = true
      DispatchQueue.global(qos: .userInitiated).async {
        let result = Result { try ShareInbox.shared().stage(item) }
        DispatchQueue.main.async {
          switch result {
          case .success:
            if let group = Bundle.main.object(forInfoDictionaryKey: "MonkeySSHShareGroup") as? String {
              notify_post(group)
            }
            self.extensionContext?.completeRequest(returningItems: nil)
          case .failure:
            self.message.text = "Couldn’t save this item. Open MonkeySSH to review pending shares and try again."
            self.cancel.isEnabled = true
          }
        }
      }
    }
  }
}
