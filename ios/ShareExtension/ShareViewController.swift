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
    let app = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "MonkeySSH"
    title.text = "Save for \(app)"
    title.numberOfLines = 0
    title.textAlignment = .center
    title.accessibilityTraits = .header
    title.adjustsFontForContentSizeCategory = true
    message.font = .preferredFont(forTextStyle: .body)
    message.adjustsFontForContentSizeCategory = true
    message.text = "After saving, open \(app) within an hour to choose a destination. Nothing is sent until you confirm."
    message.numberOfLines = 0
    message.textAlignment = .center
    save.configuration = .filled()
    save.setTitle("Save on this device", for: .normal)
    save.addTarget(self, action: #selector(saveShare), for: .touchUpInside)
    cancel.configuration = .plain()
    for button in [save, cancel] {
      button.titleLabel?.adjustsFontForContentSizeCategory = true
      button.titleLabel?.numberOfLines = 0
      button.titleLabel?.textAlignment = .center
    }
    cancel.setTitle("Cancel", for: .normal)
    cancel.addTarget(self, action: #selector(cancelShare), for: .touchUpInside)
    let stack = UIStackView(arrangedSubviews: [title, message, save, cancel])
    stack.axis = .vertical
    stack.spacing = 16
    stack.alignment = .center
    let scroll = UIScrollView()
    scroll.translatesAutoresizingMaskIntoConstraints = false
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(scroll)
    scroll.addSubview(stack)
    let frame = scroll.frameLayoutGuide
    let content = scroll.contentLayoutGuide
    let fit = content.heightAnchor.constraint(equalTo: frame.heightAnchor)
    fit.priority = .defaultLow
    NSLayoutConstraint.activate([
      scroll.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
      scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      scroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
      stack.widthAnchor.constraint(equalTo: frame.widthAnchor),
      stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      content.heightAnchor.constraint(greaterThanOrEqualTo: frame.heightAnchor),
      stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
      stack.topAnchor.constraint(greaterThanOrEqualTo: content.topAnchor, constant: 16),
      stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -16),
      save.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      cancel.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      fit
    ])
  }

  @objc private func cancelShare() {
    cancelled = true
    loading?.cancel()
    extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
  }

  @objc private func saveShare() {
    let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
    let attachments = items.flatMap { item in
      (item.attachments ?? []).map { (provider: $0, caption: item.attributedContentText?.string) }
    }
    let providers = attachments.map(\.provider)
    if providers.isEmpty, items.count == 1, let text = items.first?.attributedContentText?.string {
      save.isEnabled = false
      isModalInPresentation = true
      finish(try? SharedItem(text: text))
      return
    }
    guard (1...2).contains(providers.count) else {
      message.text = "Share one item at a time."
      return
    }
    let sources = providers.map { provider in
      ShareSource.choose(provider.registeredTypeIdentifiers.compactMap { UTType($0) },
                         name: provider.suggestedName)
    }
    let caption = providers.count == 2 ? sources.firstIndex(of: .text) : nil
    let index = caption == 0 ? 1 : 0
    guard let source = sources[index], providers.count == 1 || (caption != nil && source != .text) else {
      message.text = "Share one file or link, optionally with text."
      return
    }
    save.isEnabled = false
    isModalInPresentation = true
    let provider = providers[index]
    if let caption {
      loading = providers[caption].loadObject(ofClass: NSString.self) { [weak self] value, _ in
        let text = value as? String
        DispatchQueue.main.async {
          guard let self, !self.cancelled else { return }
          guard let text else { self.finish(nil); return }
          self.load(source, from: provider, caption: text)
        }
      }
    } else {
      load(source, from: provider, caption: attachments[index].caption)
    }
  }

  private func load(_ source: ShareSource, from provider: NSItemProvider, caption: String?) {
    switch source {
    case .link:
      loading = provider.loadObject(ofClass: NSURL.self) { [weak self] value, _ in
        guard let url = value as? URL, !url.isFileURL else { self?.finish(nil); return }
        self?.finish(try? SharedItem(link: url, caption: caption))
      }
    case .text:
      loading = provider.loadObject(ofClass: NSString.self) { [weak self] value, _ in
        self?.finish((value as? String).flatMap { try? SharedItem(text: $0) })
      }
    case .fileURL:
      // Only follow a file reference with an explicit sandbox extension.
      // Never dereference a sender-provided path using our own privileges.
      provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { [weak self] value, _ in
        guard let url = value as? URL, url.isFileURL, url.startAccessingSecurityScopedResource()
        else { self?.finish(nil); return }
        defer { url.stopAccessingSecurityScopedResource() }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
        self?.finish(try? SharedItem(file: url, suggestedName: nil, mimeType: mime, caption: caption))
      }
    case .file(let type):
      var suggested = provider.suggestedName
      if let original = suggested, !original.isEmpty, !original.contains("."),
        let suffix = type.preferredFilenameExtension {
        suggested = original + "." + suffix
      }
      let name = suggested
      loading = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { [weak self] url, _ in
        // The provider revokes this temporary file when this callback returns.
        self?.finish(url.flatMap {
          try? SharedItem(file: $0, suggestedName: name, mimeType: type.preferredMIMEType, caption: caption)
        })
      }
    }
  }

  nonisolated private func finish(_ item: SharedItem?) {
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.cancelled else { return }
      guard let item else {
        self.save.isEnabled = true
        self.isModalInPresentation = false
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
            self.save.isEnabled = true
            self.isModalInPresentation = false
          }
        }
      }
    }
  }
}
