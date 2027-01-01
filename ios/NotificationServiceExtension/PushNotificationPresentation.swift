import CryptoKit
import Foundation

// Decrypts a MonkeyMux push payload and builds the notification text the
// service extension shows. Foundation and CryptoKit only, so
// scripts/test_ios_push_notification_content.sh can compile it with swiftc
// against the shared vectors. The wire format is docs/push-notifications.md
// ("Payload"); the Dart app builds the same strings on Android.

/// Live Activity links never supply a host, command or push payload. A
/// waiting link can still show the queue if its alert has been dismissed.
enum LiveActivityLink {
  static let waiting = URL(string: "monkeyssh://activity/waiting")

  static func event(_ kind: PushEventKind, payload: String) -> URL? {
    let digest = SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
    let prefix = kind == .input || kind == .permission ? "waiting/" : ""
    return URL(string: "monkeyssh://activity/\(prefix)\(digest)")
  }
}

/// The text a decrypted push replaces the generic notification text with.
struct PushNotificationPresentation: Equatable {
  let title: String
  let body: String
  /// The host reference, so a host's notifications group together.
  let threadIdentifier: String
  /// iOS cannot discard an alert that was already sent. If the host has
  /// stale preferences, keep it generic and deliver it passively.
  var quiet = false

  /// Opens [payload] with the device key in [context] and builds the text.
  /// Returns nil when anything fails, and the caller then delivers the
  /// notification unchanged.
  static func make(
    payload: String,
    context: PushNotificationContext,
    originalBody: String,
    now: Date = Date()
  ) -> PushNotificationPresentation? {
    guard
      let plaintext = PushPayloadCipher.open(payload: payload, seed: context.seed),
      let event = PushPayloadEvent(plaintext: plaintext),
      event.kind != .clear
    else {
      return nil
    }
    return make(event: event, context: context, originalBody: originalBody, now: now)
  }

  /// Live Activities have no generic banner to deliver. Fail closed if the
  /// host is gone, the context predates per-host settings or an event is muted.
  static func liveActivity(
    payload: String, context: PushNotificationContext, now: Date = Date()
  ) -> (kind: PushEventKind, text: PushNotificationPresentation)? {
    guard
      let plaintext = PushPayloadCipher.open(payload: payload, seed: context.seed),
      let event = PushPayloadEvent(plaintext: plaintext),
      event.kind != .clear, event.kind != .test,
      context.hosts[event.hostRef] != nil,
      context.allowed[event.hostRef] != nil
    else { return nil }
    let text = make(event: event, context: context, originalBody: "MonkeySSH", now: now)
    return text.quiet ? nil : (event.kind, text)
  }

  private static func make(
    event: PushPayloadEvent, context: PushNotificationContext, originalBody: String, now: Date
  ) -> PushNotificationPresentation {
    PushNotificationPresentation(
      title: PushNotificationText.title(kind: event.kind, agent: event.agent),
      body: PushNotificationText.body(
        kind: event.kind,
        hostLabel: context.hosts[event.hostRef],
        sessionId: event.sessionId,
        windowTitle: event.windowTitle,
        originalBody: originalBody
      ),
      threadIdentifier: event.hostRef,
      quiet: !context.allows(event, now: now)
    )
  }
}

/// What the app shares with the extension through the keychain:
/// `{"v":1,"seed":"<base64url X25519 private key>","hosts":{"<hostRef>":"<label>"},"ids":{"<hostRef>":3}}`.
struct PushNotificationContext {
  let seed: Data
  let hosts: [String: String]
  let hostIds: [String: Int64]

  fileprivate let allowed: [String: [String]]
  private let mutedUntilMs: [String: Int64]

  init(
    seed: Data, hosts: [String: String], hostIds: [String: Int64] = [:],
    allowed: [String: [String]] = [:], mutedUntilMs: [String: Int64] = [:]
  ) {
    self.seed = seed
    self.hosts = hosts
    self.hostIds = hostIds
    self.allowed = allowed
    self.mutedUntilMs = mutedUntilMs
  }

  /// Mirrors pushKindAllowedByHost on Android and in the foreground.
  func allows(_ event: PushPayloadEvent, now: Date) -> Bool {
    if event.kind == .test || event.kind == .clear { return true }
    if let until = mutedUntilMs[event.hostRef], Int64(now.timeIntervalSince1970 * 1000) < until {
      return false
    }
    guard let categories = allowed[event.hostRef] else { return true }
    switch event.kind {
    case .permission, .input: return categories.contains("attention")
    case .finished: return categories.contains("finished")
    case .alert:
      if event.alertCategories.isEmpty {
        return categories.contains("bell") && categories.contains("notice")
      }
      return event.alertCategories.contains(where: categories.contains)
    case .test, .clear: return true
    }
  }

  /// Parses the stored JSON. Unknown fields are ignored; anything else
  /// malformed returns nil.
  init?(json: Data) {
    guard
      let object = try? JSONSerialization.jsonObject(with: json),
      let root = object as? [String: Any],
      PushJSON.integer(root["v"]) == 1,
      let encodedSeed = root["seed"] as? String,
      let seed = PushBase64URL.decode(encodedSeed),
      seed.count == PushPayloadCipher.keyBytes
    else {
      return nil
    }
    var hosts: [String: String] = [:]
    if let entries = root["hosts"] as? [String: Any] {
      for (hostRef, label) in entries {
        if let label = label as? String {
          hosts[hostRef] = label
        }
      }
    }
    var hostIds: [String: Int64] = [:]
    if let entries = root["ids"] as? [String: Any] {
      for (hostRef, rawId) in entries {
        if let id = PushJSON.integer(rawId) {
          hostIds[hostRef] = id
        }
      }
    }
    var allowed: [String: [String]] = [:]
    if let entries = root["allow"] as? [String: Any] {
      for (hostRef, raw) in entries {
        allowed[hostRef] = (raw as? [Any])?.compactMap { $0 as? String }
      }
    }
    var mutes: [String: Int64] = [:]
    if let entries = root["mutedUntilMs"] as? [String: Any] {
      for (hostRef, rawDeadline) in entries {
        mutes[hostRef] = PushJSON.integer(rawDeadline)
      }
    }
    self.init(
      seed: seed, hosts: hosts, hostIds: hostIds,
      allowed: allowed, mutedUntilMs: mutes
    )
  }
}

enum PushEventKind: String {
  case permission
  case input
  case finished
  case alert
  case test
  case clear
}

/// A decrypted payload. Mirrors the checks of Dart's `PushEvent.tryParse`.
struct PushPayloadEvent {
  let hostRef: String
  let kind: PushEventKind
  let alertCategories: [String]
  let ts: Int64
  /// MonkeyMux window id such as `@3`, nil when absent or malformed.
  let window: String?
  /// Native ACP bridge id, when present.
  let bridgeId: String?
  /// The MonkeyMux session, nil when absent or blank.
  let sessionId: String?
  let agent: String?
  /// The window's title (MonkeyMux 0.1.237 on), nil when absent, blank or
  /// longer than MonkeyMux sends.
  let windowTitle: String?

  init?(plaintext: Data) {
    guard
      let object = try? JSONSerialization.jsonObject(with: plaintext),
      let root = object as? [String: Any],
      PushJSON.integer(root["v"]) == 1,
      let hostRef = root["hostRef"] as? String,
      !hostRef.isEmpty,
      let kindName = root["kind"] as? String,
      let kind = PushEventKind(rawValue: kindName),
      let ts = PushJSON.integer(root["ts"]),
      ts >= 0,
      ts <= 1 << 40
    else {
      return nil
    }
    self.hostRef = hostRef
    self.kind = kind
    alertCategories = (root["alert"] as? [Any] ?? []).compactMap { $0 as? String }
      .filter { $0 == "bell" || $0 == "notice" }
    self.ts = ts
    if let rawWindow = root["window"] as? String,
      PushPayloadEvent.isValidWindowId(rawWindow)
    {
      window = rawWindow
    } else {
      window = nil
    }
    if let rawBridge = root["bridgeId"] as? String, !rawBridge.isEmpty {
      bridgeId = rawBridge
    } else {
      bridgeId = nil
    }
    if let session = root["sessionId"] as? String,
      !PushNotificationText.trimmed(session).isEmpty
    {
      sessionId = session
    } else {
      sessionId = nil
    }
    agent = root["agent"] as? String
    windowTitle = (root["title"] as? String).flatMap(PushPayloadEvent.cleanTitle)
  }

  private static func isValidWindowId(_ value: String) -> Bool {
    guard value.hasPrefix("@"), value.count > 1 else {
      return false
    }
    return value.dropFirst().unicodeScalars.allSatisfy { ("0"..."9").contains($0) }
  }

  /// Runs of whitespace and control characters become one space, as Dart's
  /// `PushEvent.tryParse` does; MonkeyMux cuts titles to 64 characters.
  static func cleanTitle(_ title: String) -> String? {
    var cleaned = String.UnicodeScalarView()
    var pendingSpace = false
    for scalar in title.unicodeScalars {
      let value = scalar.value
      if scalar.properties.isWhitespace || value <= 0x1f || (0x7f...0x9f).contains(value)
        || value == 0xfeff
      {
        pendingSpace = !cleaned.isEmpty
        continue
      }
      if pendingSpace {
        cleaned.append(" ")
        pendingSpace = false
      }
      cleaned.append(scalar)
    }
    guard !cleaned.isEmpty, cleaned.count <= 64 else {
      return nil
    }
    return String(cleaned)
  }
}

enum PushNotificationText {
  static let testBody = "Push notifications are working."

  static let agentLabels: [String: String] = [
    "claude": "Claude Code",
    "codex": "Codex",
    "copilot": "Copilot",
    "opencode": "OpenCode",
    "antigravity": "Antigravity",
    "cursor-agent": "Cursor Agent",
    "pi": "Pi",
    "hermes": "Hermes",
    "openclaw": "OpenClaw",
    "grok": "Grok",
    "muse": "Muse Code",
  ]

  /// The display name for a payload's `agent`, nil for unknown agents.
  static func agentLabel(_ agent: String?) -> String? {
    agent.flatMap { agentLabels[$0] }
  }

  static func title(kind: PushEventKind, agent: String?) -> String {
    let label = agentLabel(agent)
    switch kind {
    case .permission:
      return label.map { "\($0) needs approval" } ?? "Approval needed"
    case .input:
      return label.map { "\($0) has a question" } ?? "Input needed"
    case .finished:
      return label.map { "\($0) finished" } ?? "Agent finished"
    case .alert:
      return "Terminal alert"
    case .test, .clear:
      return "MonkeySSH"
    }
  }

  /// "<window> · <host> · <session>", each part once: the window's title,
  /// the label the app shared for the host and, with a label, the session
  /// (named after its host by default). With none of them, the original
  /// generic body. Dart's `pushNotificationText` matches this.
  static func body(
    kind: PushEventKind,
    hostLabel: String?,
    sessionId: String?,
    windowTitle: String? = nil,
    originalBody: String
  ) -> String {
    if kind == .test {
      return testBody
    }
    let label = trimmed(hostLabel)
    var parts: [String] = []
    // Compared by code point, as Dart compares strings: Swift's `==` would
    // also match canonically equivalent spellings.
    for part in [trimmed(windowTitle), label, label.isEmpty ? "" : trimmed(sessionId)]
    where !part.isEmpty
      && !parts.contains(where: { $0.unicodeScalars.elementsEqual(part.unicodeScalars) })
    {
      parts.append(part)
    }
    return parts.isEmpty ? originalBody : parts.joined(separator: " \u{00B7} ")
  }

  /// Dart's `String.trim`: strips Unicode White_Space and U+FEFF from both
  /// ends.
  static func trimmed(_ value: String?) -> String {
    guard let scalars = value?.unicodeScalars else {
      return ""
    }
    func isSpace(_ scalar: Unicode.Scalar) -> Bool {
      scalar.properties.isWhitespace || scalar.value == 0xfeff
    }
    guard
      let start = scalars.firstIndex(where: { !isSpace($0) }),
      let end = scalars.lastIndex(where: { !isSpace($0) })
    else {
      return ""
    }
    return String(String.UnicodeScalarView(scalars[start...end]))
  }
}

/// X25519 + HKDF-SHA256 + AES-256-GCM, as docs/push-notifications.md pins it.
enum PushPayloadCipher {
  static let keyBytes = 32
  static let nonceBytes = 12
  static let tagBytes = 16
  static let info = Data("monkeyssh-push-v1".utf8)

  /// Returns the plaintext, or nil when the payload is malformed or does not
  /// authenticate under this device key.
  static func open(payload: String, seed: Data) -> Data? {
    guard
      seed.count == keyBytes,
      let sealed = PushBase64URL.decode(payload),
      sealed.count > keyBytes + nonceBytes + tagBytes
    else {
      return nil
    }
    let bytes = [UInt8](sealed)
    let ephemeralPublic = Data(bytes[0..<keyBytes])
    let nonce = Data(bytes[keyBytes..<(keyBytes + nonceBytes)])
    let ciphertext = Data(bytes[(keyBytes + nonceBytes)..<(bytes.count - tagBytes)])
    let tag = Data(bytes[(bytes.count - tagBytes)...])
    do {
      let device = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: seed)
      guard let key = payloadKey(device: device, ephemeralPublic: ephemeralPublic) else {
        return nil
      }
      let box = try AES.GCM.SealedBox(
        nonce: AES.GCM.Nonce(data: nonce),
        ciphertext: ciphertext,
        tag: tag
      )
      return try AES.GCM.open(box, using: key)
    } catch {
      return nil
    }
  }

  /// The AES key both sides derive. Nil for an all-zero shared secret (a
  /// low-order ephemeral key).
  static func payloadKey(
    device: Curve25519.KeyAgreement.PrivateKey,
    ephemeralPublic: Data
  ) -> SymmetricKey? {
    guard
      let ephemeral = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephemeralPublic),
      let shared = try? device.sharedSecretFromKeyAgreement(with: ephemeral)
    else {
      return nil
    }
    let isZero = shared.withUnsafeBytes { raw in raw.allSatisfy { $0 == 0 } }
    if isZero {
      return nil
    }
    return shared.hkdfDerivedSymmetricKey(
      using: SHA256.self,
      salt: ephemeralPublic + device.publicKey.rawRepresentation,
      sharedInfo: info,
      outputByteCount: keyBytes
    )
  }
}

enum PushBase64URL {
  /// Decodes base64url with or without padding. Rejects the standard
  /// alphabet's `+` and `/`, whitespace and anything else.
  static func decode(_ value: String) -> Data? {
    var body = Substring(value)
    while body.hasSuffix("=") {
      body = body.dropLast()
    }
    let padding = value.count - body.count
    guard
      padding <= 2,
      padding == 0 || value.count % 4 == 0,
      body.count % 4 != 1,
      body.unicodeScalars.allSatisfy(isAlphabet)
    else {
      return nil
    }
    var standard = body
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    standard += String(repeating: "=", count: (4 - standard.count % 4) % 4)
    return Data(base64Encoded: standard)
  }

  private static func isAlphabet(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar {
    case "A"..."Z", "a"..."z", "0"..."9", "-", "_":
      return true
    default:
      return false
    }
  }
}

enum PushJSON {
  /// A JSON integer, rejecting booleans and numbers written with a fraction
  /// or exponent (`1.0`), as Dart's `is int` does.
  static func integer(_ value: Any?) -> Int64? {
    guard
      let number = value as? NSNumber,
      CFGetTypeID(number) != CFBooleanGetTypeID(),
      !CFNumberIsFloatType(number)
    else {
      return nil
    }
    let double = number.doubleValue
    guard double.rounded() == double, abs(double) < 9.0e15 else {
      return nil
    }
    return number.int64Value
  }
}

/// A delivered notification inspected when handling a silent `clear` push.
struct DeliveredNotificationCandidate: Equatable {
  let id: String
  let pushPayload: String?
  let localPayload: String?
}

/// Matches delivered notifications in Notification Center against a silent
/// window-close `clear` push.
enum PushNotificationClear {
  static func matchingIdentifiers(
    clearPayload: String,
    context: PushNotificationContext,
    delivered: [DeliveredNotificationCandidate]
  ) -> [String] {
    guard
      let plaintext = PushPayloadCipher.open(payload: clearPayload, seed: context.seed),
      let clear = PushPayloadEvent(plaintext: plaintext),
      clear.kind == .clear,
      let sessionId = clear.sessionId,
      let window = clear.window
    else {
      return []
    }
    let hostId = context.hostIds[clear.hostRef]
    return delivered.compactMap { candidate in
      if let pushPayload = candidate.pushPayload {
        guard
          let itemPlaintext = PushPayloadCipher.open(payload: pushPayload, seed: context.seed),
          let item = PushPayloadEvent(plaintext: itemPlaintext),
          item.kind != .clear,
          item.kind != .test,
          item.hostRef == clear.hostRef,
          item.sessionId == sessionId,
          item.window == window,
          item.ts <= clear.ts
        else {
          return nil
        }
        return candidate.id
      }
      if let localPayload = candidate.localPayload, let hostId {
        if matchesLocalPayload(
          localPayload,
          hostId: hostId,
          sessionId: sessionId,
          window: window,
          bridgeId: clear.bridgeId
        ) {
          return candidate.id
        }
      }
      return nil
    }
  }

  private static func matchesLocalPayload(
    _ raw: String,
    hostId: Int64,
    sessionId: String,
    window: String,
    bridgeId: String?
  ) -> Bool {
    guard
      let data = raw.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data),
      let root = object as? [String: Any],
      let type = root["type"] as? String,
      PushJSON.integer(root["hostId"]) == hostId
    else {
      return false
    }
    switch type {
    case "tmux-alert":
      return (root["tmuxSessionName"] as? String) == sessionId
        && (root["windowId"] as? String) == window
    case "terminal-notification":
      return (root["tmuxSessionName"] as? String) == sessionId
        && (root["tmuxWindowId"] as? String) == window
    case "acp-notification":
      if let bridgeId, (root["bridgeId"] as? String) == bridgeId {
        return true
      }
      return (root["tmuxSessionName"] as? String) == sessionId
        && (root["tmuxWindowId"] as? String) == window
    default:
      return false
    }
  }

  /// Revalidates matched candidates against a fresh delivered-notification
  /// snapshot so a newer notification that replaced the same identifier while
  /// payloads were being decrypted is never removed.
  static func confirmedIdentifiers(
    expected: [String: DeliveredNotificationCandidate],
    current: [DeliveredNotificationCandidate]
  ) -> [String] {
    current.compactMap { candidate in
      guard expected[candidate.id] == candidate else {
        return nil
      }
      return candidate.id
    }
  }
}
