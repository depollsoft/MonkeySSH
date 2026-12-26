import ActivityKit

@available(iOS 16.1, *)
struct ConnectionStatusAttributes: ActivityAttributes {
  // A change of push type requires a new activity. Older activities are local.
  var receivesPush: Bool?

  struct ContentState: Codable, Hashable {
    // Local snapshots and remote events replace one another. A suspended
    // app cannot vouch for connection counts when a push arrives.
    var connectionCount: Int?
    var connectedCount: Int?
    var workingCount: Int?
    var waitingCount: Int?

    // functions/src/message.ts sends only the ciphertext and relay time.
    var payload: String?
    var updatedAt: Int?
  }
}
