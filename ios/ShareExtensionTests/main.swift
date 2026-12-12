import Foundation

// Run as a command-line test against the same code the extension and Runner compile.
let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
let inbox = ShareInbox(directory: directory)
let source = directory.appendingPathComponent("source.png")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }

func check(_ condition: @autoclosure () throws -> Bool) rethrows {
  let ok = try condition()
  precondition(ok)
}

try Data([1, 2, 3]).write(to: source)
try inbox.stage(SharedItem(file: source, suggestedName: "../source.png", mimeType: "image/png"))
let relaunched = ShareInbox(directory: directory)
let first = try relaunched.take()
check(first?.bytes == Data([1, 2, 3]))
try check(relaunched.take() == nil)
try check(Data(contentsOf: source) == Data([1, 2, 3]))
try inbox.stage(SharedItem(text: "https://example.org"))
try check(relaunched.take()?.text == "https://example.org")
try check(inbox.take() == nil)

// A small backwards clock correction can put a newly staged item in the future.
let now = Date()
let record = directory.appendingPathComponent("share-0")
func setRecordAge(_ age: TimeInterval) throws {
  try FileManager.default.setAttributes(
    [.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: record.path
  )
  try inbox.prune(now: now)
}
try inbox.stage(SharedItem(text: "recent"))
try setRecordAge(-10)
try check(relaunched.take()?.text == "recent")
try check(inbox.take() == nil)
for age in [-61.0, ShareInbox.lifetime + 1] {
  try inbox.stage(SharedItem(text: "invalid age"))
  try setRecordAge(age)
  check(!FileManager.default.fileExists(atPath: record.path))
}

try Data(count: SharedItem.maxBytes + 1).write(to: source)
do {
  _ = try SharedItem(file: source, suggestedName: nil, mimeType: nil)
  fatalError("large file was accepted")
} catch ShareError.invalid {}
do {
  _ = try SharedItem(text: String(repeating: "é", count: 32769))
  fatalError("text limit was not in UTF-8 bytes")
} catch ShareError.invalid {}
for index in 0..<3 { try inbox.stage(SharedItem(text: "item \(index)")) }
do {
  try inbox.stage(SharedItem(text: "overflow"))
  fatalError("overwrote pending share")
} catch ShareError.full {}
try inbox.prune(now: Date().addingTimeInterval(ShareInbox.lifetime + 1))
try check(inbox.take() == nil)
check(FileManager.default.fileExists(atPath: source.path))
print("Share inbox tests passed")
