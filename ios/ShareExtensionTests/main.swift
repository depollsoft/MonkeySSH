import Foundation
import UniformTypeIdentifiers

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

check(ShareSource.choose([.fileURL], name: nil) == .fileURL)
check(ShareSource.choose([.movie], name: nil) == .file(.movie))
check(ShareSource.choose([.url, .mpeg4Movie], name: nil) == .file(.mpeg4Movie))
check(ShareSource.choose([.url, .png], name: nil) == .file(.png))
check(ShareSource.choose([.plainText], name: "notes.txt") == .file(.plainText))
check(ShareSource.choose([.url, .plainText], name: nil) == .link)
check(ShareSource.choose([.url, .plainText], name: "example.com") == .link)
check(ShareSource.choose([.rtf, .plainText, .url], name: "example.com") == .link)
check(ShareSource.choose([.url, .propertyList], name: "example.com") == .link)
check(ShareSource.choose([.plainText, .url], name: "report.txt") == .link)
check(ShareSource.choose([.fileURL, .plainText], name: "report.txt") == .file(.plainText))
check(ShareSource.choose([.plainText], name: nil) == .text)
check((try? SharedItem(text: "  ")) == nil)
try Data([1, 2, 3]).write(to: source)
let blankCaption = try SharedItem(file: source, suggestedName: nil, mimeType: nil, caption: " \n ")
check(blankCaption.text == nil && blankCaption.bytes == Data([1, 2, 3]))
let tooLong = String(repeating: "é", count: 32769)
check((try? SharedItem(file: source, suggestedName: nil, mimeType: nil, caption: tooLong)) == nil)
let attributed = NSAttributedString(string: "a text selection")
try check(SharedItem(text: attributed.string).text == "a text selection")
do {
  _ = try SharedItem(file: source, suggestedName: "../source.png", mimeType: "image/png")
  fatalError("path accepted as a file name")
} catch ShareError.invalid {}
try inbox.stage(SharedItem(file: source, suggestedName: "Shot 12:34.png", mimeType: "image/png", caption: "see this"))
let relaunched = ShareInbox(directory: directory)
let first = try relaunched.take()
check(first?.item.text == "see this")
check(first?.item.name == "Shot 12_34.png")
check(first?.item.bytes == Data([1, 2, 3]))
try check(relaunched.take() == nil)
try check(Data(contentsOf: source) == Data([1, 2, 3]))
try inbox.stage(SharedItem(text: "https://example.org"))
try check(relaunched.take()?.item.text == "https://example.org")
try check(inbox.take() == nil)

// A small backwards clock correction can put a newly staged item in the future.
let now = Date()
let link = URL(string: "https://example.org")!
try check(SharedItem(link: link, caption: attributed.string).text == "a text selection\nhttps://example.org")
try check(SharedItem(link: link, caption: link.absoluteString).text == link.absoluteString)
check((try? SharedItem(link: link, caption: tooLong)) == nil)
try check(SharedItem(file: source, suggestedName: nil, mimeType: nil, caption: attributed.string).text == attributed.string)
let record = directory.appendingPathComponent("share-0")
func setRecordAge(_ age: TimeInterval) throws {
  try FileManager.default.setAttributes(
    [.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: record.path
  )
  try inbox.prune(now: now)
}
try inbox.stage(SharedItem(text: "recent"))
try setRecordAge(-10)
try check(relaunched.take()?.item.text == "recent")
try check(inbox.take() == nil)
for age in [-61.0, ShareInbox.lifetime + 1] {
  try inbox.stage(SharedItem(text: "invalid age"))
  try setRecordAge(age)
  check(!FileManager.default.fileExists(atPath: record.path))
}

// A bad record at the head does not need another foreground event to drain.
try Data("invalid plist".utf8).write(to: record)
try setRecordAge(120)
try inbox.stage(SharedItem(text: "following"))
try check(inbox.take()?.item.text == "following")
try check(inbox.take() == nil)
try inbox.stage(SharedItem(text: "older"))
try setRecordAge(1800)
let older = try inbox.take()
check((older?.remainingMs ?? 0) > 0 && (older?.remainingMs ?? Int.max) <= 1_800_000)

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
