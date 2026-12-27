import ActivityKit
import CryptoKit
import SwiftUI
import UIKit
import WidgetKit

@available(iOS 16.1, *)
struct ConnectionStatusLiveActivityWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: ConnectionStatusAttributes.self) { context in
      let summary = Summary(context)
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 8) {
          monkeyLogo(size: 20)
          Text(summary.title)
            .font(.headline)
            .lineLimit(2)
            .privacySensitive(summary.isEvent)
          Spacer(minLength: 4)
          statusBadge(summary)
        }
        Text(summary.detail)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(2)
          .privacySensitive(summary.isEvent)
      }
      .foregroundStyle(.white)
      .padding()
      .widgetURL(summary.url)
      .activityBackgroundTint(Color.black)
      .activitySystemActionForegroundColor(Color.green)
    } dynamicIsland: { context in
      let summary = Summary(context)
      return DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          HStack(spacing: 6) {
            monkeyLogo(size: 22, style: .dynamicIsland)
            Text("MonkeySSH").font(.caption.bold())
          }
        }
        DynamicIslandExpandedRegion(.trailing) {
          statusBadge(summary)
        }
        DynamicIslandExpandedRegion(.bottom) {
          VStack(alignment: .leading, spacing: 3) {
            Text(summary.title).font(.headline).lineLimit(1)
            Text(summary.detail)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(2)
          }
          .privacySensitive(summary.isEvent)
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      } compactLeading: {
        monkeyLogo(size: 28, style: .dynamicIsland)
      } compactTrailing: {
        HStack(spacing: 2) {
          if let symbol = summary.symbol {
            Image(systemName: symbol).foregroundStyle(summary.tint)
          }
          if let count = summary.count {
            Text("\(count)").monospacedDigit()
          }
        }
        .font(.caption.bold())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(summary.title))
        .privacySensitive(summary.isEvent)
      } minimal: {
        if let symbol = summary.symbol {
          Image(systemName: symbol)
            .foregroundStyle(summary.tint)
            .accessibilityLabel(Text(summary.title))
            .privacySensitive(summary.isEvent)
        } else {
          monkeyLogo(size: 28, style: .dynamicIsland, accessibilityLabel: "MonkeySSH")
        }
      }
      .widgetURL(summary.url)
    }
  }

  private func statusBadge(_ summary: Summary) -> some View {
    HStack(spacing: 4) {
      if let symbol = summary.symbol {
        Image(systemName: symbol).foregroundStyle(summary.tint)
      }
      if let date = summary.date {
        Text(date, style: .relative).monospacedDigit()
      } else {
        Text(summary.badge)
      }
    }
    .font(.caption)
    .lineLimit(1)
    .layoutPriority(1)
  }

  private struct Summary {
    var title = "MonkeySSH"
    var detail = "Open MonkeySSH for current status"
    var badge = "SSH"
    var url: URL?
    var symbol: String?
    var tint = Color.green
    var count: Int?
    var date: Date?
    var isEvent: Bool { date != nil }

    init(_ context: ActivityViewContext<ConnectionStatusAttributes>) {
      let state = context.state
      if let total = state.connectionCount, let connected = state.connectedCount {
        let waiting = state.waitingCount ?? 0
        let working = state.workingCount ?? 0
        badge = connected == total ? "\(total) connected" : "\(connected)/\(total) connected"
        title = [waiting > 0 ? "\(waiting) waiting on you" : nil,
                 working > 0 ? "\(working) working" : nil]
          .compactMap { $0 }.joined(separator: " · ")
        if title.isEmpty { title = total == 1 ? "1 SSH connection" : "\(total) SSH connections" }
        detail = "Last known SSH status"
        count = waiting > 0 ? waiting : (working > 0 ? working : total)
        if waiting > 0 {
          symbol = "exclamationmark.bubble.fill"
          tint = .orange
        } else if working > 0 {
          symbol = "gearshape.fill"
        }
        return
      }

      // ActivityKit replaces the entire snapshot. Never infer connection
      // counts from an event or show details after the relay's stale date.
      symbol = "clock"
      tint = .secondary
      if #available(iOS 16.2, *), context.isStale { return }
      guard let payload = state.payload, let timestamp = state.updatedAt,
        let group = PushNotificationContextKeychain.accessGroup(),
        let data = PushNotificationContextKeychain.read(accessGroup: group),
        let preferences = PushNotificationContext(json: data),
        let event = PushNotificationPresentation.liveActivity(payload: payload, context: preferences)
      else { return }
      // A link can select a delivered push, never supply its own target.
      let digest = SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
      url = URL(string: "monkeyssh://activity/\(digest)")
      tint = .green
      title = event.text.title
      detail = event.text.body
      date = Date(timeIntervalSince1970: TimeInterval(timestamp))
      switch event.kind {
      case .permission:
        symbol = "hand.raised.fill"
        tint = .orange
      case .input:
        symbol = "questionmark.bubble.fill"
        tint = .orange
      case .finished: symbol = "checkmark.circle.fill"
      case .alert: symbol = "bell.fill"
      case .clear, .test: break
      }
    }
  }

  private enum MonkeyLogoStyle {
    case fullColor
    case dynamicIsland
  }

  private enum MonkeyLogoAssetAvailability {
    static let lock = NSLock()
    static var availabilityByName: [String: Bool] = [:]
    static var loggedMissingAssetNames: Set<String> = []

    static func assetNameIfAvailable(_ assetName: String) -> String? {
      lock.lock()
      if let isAvailable = availabilityByName[assetName] {
        lock.unlock()
        return isAvailable ? assetName : nil
      }
      lock.unlock()

      let isAvailable = UIImage(
        named: assetName,
        in: .main,
        compatibleWith: nil
      ) != nil

      var shouldLogMissing = false
      lock.lock()
      availabilityByName[assetName] = isAvailable
      if !isAvailable {
        shouldLogMissing = loggedMissingAssetNames.insert(assetName).inserted
      }
      lock.unlock()

      if shouldLogMissing {
        NSLog("Missing \(assetName) asset in live activity bundle.")
      }
      return isAvailable ? assetName : nil
    }
  }

  @ViewBuilder
  private func monkeyLogo(
    size: CGFloat,
    style: MonkeyLogoStyle = .fullColor,
    accessibilityLabel: String? = nil
  ) -> some View {
    if let accessibilityLabel {
      baseMonkeyLogo(size: size, style: style)
        .accessibilityLabel(Text(accessibilityLabel))
    } else {
      baseMonkeyLogo(size: size, style: style)
        .accessibilityHidden(true)
    }
  }

  @ViewBuilder
  private func baseMonkeyLogo(
    size: CGFloat,
    style: MonkeyLogoStyle
  ) -> some View {
    switch style {
      case .fullColor:
        if let assetName = fullColorMonkeyLogoAssetName() {
          Image(assetName)
            .resizable()
            .interpolation(.high)
            .renderingMode(.original)
            .scaledToFit()
            .frame(width: size, height: size)
        } else {
          fallbackMonkeyLogo(size: size, style: style)
        }
      case .dynamicIsland:
        if let assetName = dynamicIslandMonkeyLogoAssetName() {
          Image(assetName)
            .resizable()
            .interpolation(.high)
            .renderingMode(.original)
            .scaledToFit()
            .frame(width: size, height: size)
        } else {
          fallbackMonkeyLogo(size: size, style: style)
        }
    }
  }

  @ViewBuilder
  private func fallbackMonkeyLogo(
    size: CGFloat,
    style: MonkeyLogoStyle
  ) -> some View {
    switch style {
      case .fullColor:
        Image(systemName: "terminal.fill")
          .resizable()
          .scaledToFit()
          .frame(width: size, height: size)
          .foregroundStyle(.white)
      case .dynamicIsland:
        Image(systemName: "network")
          .resizable()
          .scaledToFit()
          .frame(width: size, height: size)
          .foregroundStyle(.white)
    }
  }

  private func fullColorMonkeyLogoAssetName() -> String? {
    MonkeyLogoAssetAvailability.assetNameIfAvailable("MonkeySSHDynamicIslandIcon")
  }

  private func dynamicIslandMonkeyLogoAssetName() -> String? {
    let bundleIdentifier = Bundle.main.bundleIdentifier ?? ""
    let assetName =
      bundleIdentifier.contains(".private.")
      ? "DynamicIslandMonkeyMonochromePrivate"
      : "DynamicIslandMonkeyMonochrome"
    return MonkeyLogoAssetAvailability.assetNameIfAvailable(assetName)
  }
}
