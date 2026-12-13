import ActivityKit
import Foundation

@available(iOS 16.1, *)
struct ConnectionStatusAttributes: ActivityAttributes {
  // Only counts, a timestamp and a random, process-local lookup key cross
  // into ActivityKit. No remote strings, identifiers or routes.
  struct Agents: Codable, Hashable {
    let running: Int
    let requests: Int
    let tapId: UUID?
    let observedAt: Date

    var staleDate: Date { observedAt.addingTimeInterval(120) }

    var headline: String {
      if requests > 0 {
        return requests == 1 ? "1 request waiting" : "\(requests) requests waiting"
      }
      return running == 1 ? "1 agent running" : "\(running) agents running"
    }

    var history: String {
      let requestCount = requests == 1 ? "1 request" : "\(requests) requests"
      let agentCount = running == 1 ? "1 agent running" : "\(running) agents running"
      if requests == 0 { return agentCount }
      if running == 0 { return requestCount }
      return "\(requestCount) · \(running) running"
    }

    var symbol: String {
      requests > 0 ? "exclamationmark.bubble.fill" : "bolt.fill"
    }

    var compactCount: String {
      let count = requests > 0 ? requests : running
      return count > 99 ? "99+" : String(count)
    }
  }

  struct ContentState: Codable, Hashable {
    let connectionCount: Int
    let connectedCount: Int
    // Optional for activities created before the app was upgraded.
    var agents: Agents?

    var sshSummary: String {
      "\(connectedCount)/\(connectionCount) SSH connected"
    }

    // On iOS 16.1, which lacks a scheduled stale transition, evaluate
    // freshness at render time. Dart rechecks it independently at tap time.
    func isExpired(at date: Date) -> Bool {
      guard let agents else { return false }
      return date >= agents.staleDate
    }

    func headline(stale: Bool) -> String {
      guard let agents else { return sshSummary }
      return stale ? "Status out of date" : agents.headline
    }

    func destination(stale: Bool) -> URL? {
      // Preserve the former resume-in-place behavior for SSH-only users.
      guard let agents else { return nil }
      guard !stale, let id = agents.tapId else {
        return URL(string: "monkeyssh://activity")
      }
      return URL(string: "monkeyssh://activity?id=\(id.uuidString.lowercased())")
    }
  }
}
