import Foundation

/// One atomic record per share. No provider-supplied path is used for storage or deletion.
struct SharedItem: Codable {
  static let maxBytes = 10 * 1024 * 1024
  let text: String?
  let name: String?
  let mime: String?
  let bytes: Data?

  init(text: String) throws {
    guard !text.isEmpty, text.utf8.count <= 64 * 1024 else { throw ShareError.invalid }
    self.text = text
    name = nil
    mime = nil
    bytes = nil
  }

  init(file: URL, suggestedName: String?, mimeType: String?) throws {
    text = nil
    name = (suggestedName?.isEmpty == false ? suggestedName : nil) ?? file.lastPathComponent
    mime = mimeType
    guard (name?.utf8.count ?? 0) <= 255 else { throw ShareError.invalid }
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
  private func access<T>(now: Date? = nil, _ action: ([URL]) throws -> T) throws -> T {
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
        return try action(records.sorted { $0.1 < $1.1 }.map { $0.0 })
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
          try record.write(to: url, options: [.atomic, .completeFileProtection])
          return
        }
      }
      throw ShareError.full
    }
  }

  func prune(now: Date? = nil) throws {
    try access(now: now) { _ in }
  }

  func take() throws -> SharedItem? {
    try access() { records in
      guard let url = records.first else { return nil }
      let data: Data
      do {
        data = try SharedItem.read(url, limit: SharedItem.maxBytes + 256 * 1024)
      } catch ShareError.invalid {
        try FileManager.default.removeItem(at: url)
        throw ShareError.invalid
      }
      try FileManager.default.removeItem(at: url)
      return try PropertyListDecoder().decode(SharedItem.self, from: data)
    }
  }
}
