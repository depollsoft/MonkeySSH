import CryptoKit
import Foundation

// Decrypts a MonkeyMux push payload and builds the notification text the
// service extension shows. Foundation and CryptoKit only, so
// scripts/test_ios_push_notification_content.sh can compile it with swiftc
// against the shared vectors. The wire format is docs/push-notifications.md
// ("Payload"); the Dart app builds the same strings on Android.

/// The text a decrypted push replaces the generic notification text with.
struct PushNotificationPresentation: Equatable {
  let title: String
  let body: String
  /// The host reference, so a host's notifications group together.
  let threadIdentifier: String

  /// Opens [payload] with the device key in [context] and builds the text.
  /// Returns nil when anything fails, and the caller then delivers the
  /// notification unchanged.
  static func make(
    payload: String,
    context: PushNotificationContext,
    originalBody: String,
    consent: () -> String? = { nil },
    now: Int64 = Int64(Date().timeIntervalSince1970)
  ) -> PushNotificationPresentation? {
    guard
      let plaintext = PushPayloadCipher.open(payload: payload, seed: context.seed),
      let event = PushPayloadEvent(plaintext: plaintext),
      event.kind != .clear
    else {
      return nil
    }
    if event.sequence != nil || event.question != nil {
      let text = event.preview(context: context, consent: consent, now: now)
      return PushNotificationPresentation(
        title: PushNotificationText.title(kind: event.kind, agent: event.agent),
        body: text ?? PushNotificationText.body(
          kind: event.kind, hostLabel: context.hosts[event.hostRef],
          sessionId: event.sessionId, originalBody: originalBody),
        threadIdentifier: event.hostRef
      )
    }
    return PushNotificationPresentation(
      title: PushNotificationText.title(kind: event.kind, agent: event.agent),
      body: PushNotificationText.body(
        kind: event.kind,
        hostLabel: context.hosts[event.hostRef],
        sessionId: event.sessionId,
        windowTitle: event.windowTitle,
        originalBody: originalBody
      ),
      threadIdentifier: event.hostRef
    )
  }
}

/// What the app shares with the extension through the keychain:
/// `{"v":1,"seed":"<base64url X25519 private key>","hosts":{"<hostRef>":"<label>"},"ids":{"<hostRef>":3}}`.
struct PushNotificationContext {
  let seed: Data
  let hosts: [String: String]
  let hostIds: [String: Int64]
  let deviceId: String?
  let allowed: [String: [String]]

  init(seed: Data, hosts: [String: String], hostIds: [String: Int64] = [:],
       deviceId: String? = nil, allowed: [String: [String]] = [:]) {
    self.seed = seed
    self.hosts = hosts
    self.hostIds = hostIds
    self.deviceId = deviceId
    self.allowed = allowed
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
    self.init(seed: seed, hosts: hosts, hostIds: hostIds,
      deviceId: root["deviceId"] as? String, allowed: root["allow"] as? [String: [String]] ?? [:])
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
  let question: String?
  let sequence: Int64?
  let asked: Int64?
  let grant: String?
  let sessionRef: String?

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
    question = root["question"] as? String
    sequence = PushJSON.integer(root["requestSequence"])
    asked = PushJSON.integer(root["asked"])
    grant = root["questionGrant"] as? String
    sessionRef = root["acpSessionRef"] as? String
    self.hostRef = hostRef
    self.kind = kind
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

  // BEGIN generated question risks (tool/sync_question_policy.dart)
  private static let wordBoundaries = [
    #"(\p{Lu})(\p{Lu}\p{Ll})"#,
    #"([\p{Ll}\p{N}])(\p{Lu})"#,
  ]
  private static let literalRisks = [
    #"[\p{C}\p{Zl}\p{Zp}�͏⠀ㅤ]|^\p{Z}|\p{Z}$|\p{M}{4}"#,
    #"[\\/<>{}\[\]|$=;\x60@]|&&|--[a-z]|(?:https?|ftp|file|data|mailto|javascript):|www\."#,
    #"(?:^|[^a-z])(?:rm|cat|git|npm|npx|pip|docker|kubectl|python[0-9]*|echo|printf|export|sh|ls|cd|mv|cp|brew)\p{Zs}+(?:-|[a-z0-9])"#,
  ].joined(separator: "|")
  private static let questionRisks = [
    #"(?:^|[^a-z])(?:sudo|bash|zsh|powershell|cmd|curl|wget|chmod|chown|eval|exec|whoami|ssh)(?:$|[^a-z])"#,
    #"passw|pass[ _-]?(?:word|code|phrase)|one[ _-]?time[ _-]?(?:code|pin|pass)|verification[ _-]?code|credential|secret|token|private|auth|pwd|keychain|(?:api|access|public|signing|ssh|encryption|decryption|licen[cs]e)[_ -]?keys?"#,
    #"(?:^|[^a-z])(?:keys?|pins?|cards?|otp|mfa|2fa|cvv|cvc|ssn)(?:$|[^a-z])|2[ _-]?fa(?:$|[^a-z])|(?:pin|mfa|otp|2fa|cvv|cvc)(?:code|value|number|input)|(?:bank|device|user|access|numeric)pin|(?:debit|payment|gift)[ _-]?cards?|card[ _-]?(?:number|holder|pin|code|details)"#,
    #"login|sign[ _-]?in|security|verification|recovery|challenge|certificate|user[ _-]?name|account|credit|e[-_ ]?mail|payment|wallet|identity|signature|(?:passport|routing|phone)[ _-]?number|social[ _-]?security|biometric|bearer|mnemonic"#,
    #"contraseña|senha|mot de passe|парол|كلمة المرور|पासवर्ड|密码|密碼|パスワード|비밀번호|암호|認証|验证码|暗証"#,
    #"permission|permit|consent|approv|allow|den(y|ial)|grant|reject|execute|command|delete|destructive|terminal|shell|raw[ _-]?(?:input|output)|tool[ _-]?(?:call|input|output)|(?:^|[^a-z])(?:url|uri|cmd|stdin|stdout|stderr|jsonrpc)(?:$|[^a-z])|^yes$|^no$"#,
    #"permissão|permitir|rechazar|eliminar|borrar|excluir|autorizar|ausführen|löschen|erlauben|ablehnen|autoriser|supprimer|exécuter|rejeitar|удалить|許可|拒否|削除|実行|允许|允許|拒绝|删除|執行|执行"#,
    #"(?:^|\p{Z})-[a-z]+(?:$|\p{Z})|[a-z][a-z0-9+.-]*:[^\p{Z}]|^(?:ls|pwd|uname|id|env|date|ps|exit|reboot)$"#,
    #"[\p{L}\p{N}][.。．][a-z0-9]|(?:^|\p{Z})\.[a-z]|[a-z0-9]_[a-z0-9]|[a-z0-9_-]{24}|[a-f0-9]{16}|[0-9]{6}|(?:sk|pk|ghp|xox[baprs])[-_]"#,
    #"(?:yes\p{Zs}+or\p{Zs}+no|(?:would you like|do you want) me to |is it (?:ok|okay) to )"#,
    #"…|\.{3}|[?？؟].+|(?:should|could|would) (?:i|we|you)$|needs your input to continue|should i do next|proceed|(?:i|we) (?:overwrite|remove) |(?:can|may) (?:i|we) (?:update|change|modify|open|read|write|run) "#,
  ].joined(separator: "|")
  // END generated question risks

  // Validate only the decrypted prompt. Schema fields never reach the extension.
  private static let literal = try? NSRegularExpression(
    pattern: literalRisks, options: .caseInsensitive)
  private static let blocked = try? NSRegularExpression(
    pattern: questionRisks, options: .caseInsensitive)

  private static func isPlainQuestion(_ text: String) -> Bool {
    guard text.unicodeScalars.count <= 96, let blocked, let literal,
      literal.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) == nil,
      text.range(of: #"\p{L}.*\p{L}"#, options: .regularExpression) != nil
    else { return false }
    func allowed(_ value: String) -> Bool {
      blocked.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) == nil
    }
    guard allowed(text) else { return false }
    let words = wordBoundaries.reduce(text) { value, pattern in
      value.replacingOccurrences(of: pattern, with: "$1 $2", options: .regularExpression)
    }
    return words == text || allowed(words)
  }

  // Unchanged hosts keep the original epoch. The other entries invalidate
  // only a single saved host, including its in-flight pushes.
  private static func epoch(_ choice: String, host: Int64) -> String? {
    let parts = choice.split(separator: ",", omittingEmptySubsequences: false)
    let uuid = "[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}"
    guard let first = parts.first, first.utf8.count == 41,
      first.range(of: "^v1:" + uuid + ":[01]$", options: .regularExpression) != nil
    else { return nil }
    var epoch = String(first.split(separator: ":")[1])
    var seen = Set<Int64>()
    for part in parts.dropFirst() {
      let pair = part.split(separator: ":", omittingEmptySubsequences: false)
      guard pair.count == 2, let id = Int64(pair[0]), id > 0, String(id) == pair[0],
        seen.insert(id).inserted, pair[1].utf8.count == 36,
        pair[1].range(of: "^" + uuid + "$", options: .regularExpression) != nil
      else { return nil }
      if id == host { epoch = String(pair[1]) }
    }
    return epoch
  }

  func preview(context: PushNotificationContext, consent: () -> String?, now: Int64) -> String? {
    guard kind == .input, let question, let sequence, sequence > 0, window != nil,
      let sessionId, let bridgeId, let sessionRef,
      bridgeId.utf8.count == 32, sessionRef.utf8.count == 64,
      bridgeId.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil,
      sessionRef.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
      let asked, asked <= ts, ts <= now + 30, asked >= now - 300,
      let host = context.hostIds[hostRef], context.hosts[hostRef] != nil,
      context.allowed[hostRef]?.contains("attention") == true,
      let device = context.deviceId, !device.isEmpty, let choice = consent(),
      let epoch = Self.epoch(choice, host: host),
      Self.isPlainQuestion(question)
    else { return nil }
    let mac = HMAC<SHA256>.authenticationCode(
      for: Data("question-v1\n\(device)\n\(hostRef)\n\(sessionId)".utf8),
      using: SymmetricKey(data: Data(epoch.utf8)))
    // Recheck the protected choice and context after validation. A change
    // to a different host's epoch cannot revoke this one.
    let expected = mac.map { String(format: "%02x", $0) }.joined()
    guard expected == grant, let current = consent(),
      Self.epoch(current, host: host) == epoch
    else { return nil }
    return question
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
