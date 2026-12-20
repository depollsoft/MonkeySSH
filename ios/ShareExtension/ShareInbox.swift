import Foundation
import UniformTypeIdentifiers

/// Select one representation without treating a file URL as the file's bytes.
enum ShareSource: Equatable {
  case file(UTType), fileURL, link, text

  static func choose(_ types: [UTType], name: String?) -> ShareSource? {
    let isFile = types.contains { $0.conforms(to: .fileURL) }
    let hasExtension = !(name.map { ($0 as NSString).pathExtension } ?? "").isEmpty
    if let image = types.first(where: { $0.conforms(to: .image) }) { return .file(image) }
    if let movie = types.first(where: { $0.conforms(to: .movie) }) { return .file(movie) }
    let data = types.first { $0.conforms(to: .data) && !$0.conforms(to: .url) }
    if isFile { return data.map(Self.file) ?? .fileURL }
    // A link title such as example.com is not evidence of a text file.
    let hasLink = types.contains { $0.conforms(to: .url) }
    if let data, hasExtension && !data.conforms(to: .html),
      !hasLink || (!data.conforms(to: .text) && !data.conforms(to: .propertyList)
        && !data.conforms(to: .rtf)) { return .file(data) }
    if hasLink { return .link }
    if types.contains(where: { $0.conforms(to: .plainText) }) { return .text }
    return data.map(Self.file)
  }
}

/// One atomic record per share. No provider-supplied path is used for storage or deletion.
struct SharedItem: Codable {
  static let maxBytes = 10 * 1024 * 1024
  let text: String?
  let name: String?
  let mime: String?
  let bytes: Data?

  init(text: String) throws {
    guard text.utf8.count <= 64 * 1024,
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ShareError.invalid }
    self.text = text
    name = nil
    mime = nil
    bytes = nil
  }

  init(link: URL, caption: String?) throws {
    let url = link.absoluteString
    let label = caption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    try self.init(text: label.isEmpty || label == url ? url : label + "\n" + url)
  }

  init(file: URL, suggestedName: String?, mimeType: String?, caption: String? = nil) throws {
    if let caption, !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      text = try SharedItem(text: caption).text
    } else {
      text = nil
    }
    let original = (suggestedName?.isEmpty == false ? suggestedName : nil) ?? file.lastPathComponent
    let trimmed = original.trimmingCharacters(in: .whitespaces)
    let unsafe = CharacterSet.controlCharacters
      .union(CharacterSet(charactersIn: "/\\"))
      .union(CharacterSet(charactersIn: "\u{202A}"..."\u{202E}"))
      .union(CharacterSet(charactersIn: "\u{2066}"..."\u{2069}"))
    guard trimmed != ".", trimmed != "..",
      trimmed.rangeOfCharacter(from: unsafe) == nil else { throw ShareError.invalid }
    name = trimmed.isEmpty || trimmed.utf8.count > 255
      ? "attachment" : trimmed.replacingOccurrences(of: ":", with: "_")
    mime = mimeType
    bytes = try Self.read(file, limit: Self.maxBytes)
  }

  static func read(_ url: URL, limit: Int) throws -> Data {
    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
    guard values.isRegularFile == true, let size = values.fileSize, size <= limit else {
      throw ShareError.invalid
    }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var data = Data()
    while let chunk = try handle.read(upToCount: min(limit + 1 - data.count, 64 * 1024)),
      !chunk.isEmpty {
      data.append(chunk)
      guard data.count <= limit else { throw ShareError.invalid }
    }
    guard data.count == size else { throw ShareError.invalid }
    return data
  }
}

enum ShareError: Error {
  case unavailable, full, invalid
}

struct ShareInbox {
  static let lifetime: TimeInterval = 3600
  // A small backwards clock adjustment can put a fresh record ahead of us.
  private static let futureTolerance: TimeInterval = 60
  let directory: URL

  static func shared() throws -> ShareInbox {
    guard let group = Bundle.main.object(forInfoDictionaryKey: "MonkeySSHShareGroup") as? String,
      let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    else { throw ShareError.unavailable }
    return ShareInbox(directory: root.appendingPathComponent("Library/Caches/IncomingShares"))
  }

  // Coordinate the read/remove pair with concurrent extension invocations.
  private func access<T>(now: Date? = nil, _ action: ([(URL, Date)]) throws -> T) throws -> T {
    let files = FileManager.default
    try files.createDirectory(at: directory, withIntermediateDirectories: true)
    var error: NSError?
    var result: Result<T, Error> = .failure(ShareError.unavailable)
    NSFileCoordinator().coordinate(writingItemAt: directory, options: [], error: &error) { root in
      result = Result {
        let now = now ?? Date()
        var records: [(URL, Date)] = []
        for index in 0..<3 {
          let url = root.appendingPathComponent("share-\(index)")
          guard files.fileExists(atPath: url.path) else { continue }
          let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
          guard values.isRegularFile == true, let date = values.contentModificationDate,
            (-Self.futureTolerance..<Self.lifetime).contains(now.timeIntervalSince(date)) else {
            if values.isRegularFile == true { try files.removeItem(at: url) }
            continue
          }
          records.append((url, date))
        }
        return try action(records.sorted { $0.1 < $1.1 })
      }
    }
    if let error { throw error }
    return try result.get()
  }

  func stage(_ item: SharedItem) throws {
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    let record = try encoder.encode(item)
    try access() { _ in
      for index in 0..<3 {
        let url = directory.appendingPathComponent("share-\(index)")
        if !FileManager.default.fileExists(atPath: url.path) {
          #if os(macOS)
          // The standalone macOS fixture can run while the Mac is locked.
          // Protected writes are unavailable there. Both iOS targets, including
          // simulator builds, always use complete protection.
          try record.write(to: url, options: .atomic)
          #else
          try record.write(to: url, options: [.atomic, .completeFileProtection])
          #endif
          return
        }
      }
      throw ShareError.full
    }
  }

  func prune(now: Date? = nil) throws {
    try access(now: now) { _ in }
  }

  func take() throws -> (item: SharedItem, remainingMs: Int)? {
    try access { records in
      for (url, date) in records {
        let data: Data
        do {
          data = try SharedItem.read(url, limit: SharedItem.maxBytes + 256 * 1024)
        } catch ShareError.invalid {
          try FileManager.default.removeItem(at: url)
          continue
        }
        try FileManager.default.removeItem(at: url)
        // A consumed, malformed record must not strand later records. Real
        // I/O failures above still propagate, without spinning on retries.
        guard let item = try? PropertyListDecoder().decode(SharedItem.self, from: data) else {
          continue
        }
        let remaining = Self.lifetime - max(0, Date().timeIntervalSince(date))
        if remaining > 0 { return (item, Int(remaining * 1000)) }
      }
      return nil
    }
  }
}
