import ActivityKit
import SwiftUI
import UIKit
import WidgetKit

@available(iOS 16.1, *)
struct ConnectionStatusLiveActivityWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: ConnectionStatusAttributes.self) { context in
      let stale = isStale(context)
      lockScreen(context.state, stale: stale)
        .activityBackgroundTint(.black)
        .activitySystemActionForegroundColor(.white)
        .widgetURL(context.state.destination(stale: stale))
    } dynamicIsland: { context in
      let stale = isStale(context)
      return DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          HStack(spacing: 6) {
            monkeyLogo(size: 22, style: .dynamicIsland)
            Text("MonkeySSH").font(.caption.bold())
          }
        }
        DynamicIslandExpandedRegion(.trailing) {
          if context.state.agents != nil && !stale {
            Text(context.state.sshSummary).font(.caption)
          }
        }
        DynamicIslandExpandedRegion(.bottom) {
          summary(context.state, stale: stale, inIsland: true)
        }
      } compactLeading: {
        monkeyLogo(size: 22, style: .dynamicIsland, accessibilityLabel: "MonkeySSH")
      } compactTrailing: {
        compact(context.state, stale: stale)
      } minimal: {
        if let agents = context.state.agents {
          signal(agents, stale: stale)
        } else {
          monkeyLogo(size: 22, style: .dynamicIsland, accessibilityLabel: "MonkeySSH")
        }
      }
      .widgetURL(context.state.destination(stale: stale))
    }
  }

  private func isStale(_ context: ActivityViewContext<ConnectionStatusAttributes>) -> Bool {
    if #available(iOS 16.2, *), context.isStale { return true }
    return context.state.isExpired(at: Date())
  }

  private func lockScreen(
    _ state: ConnectionStatusAttributes.ContentState, stale: Bool
  ) -> some View {
    HStack(spacing: 12) {
      monkeyLogo(size: 32)
      summary(state, stale: stale)
    }
    .padding()
    .foregroundStyle(.white)
  }

  @ViewBuilder
  private func compact(
    _ state: ConnectionStatusAttributes.ContentState, stale: Bool
  ) -> some View {
    if let agents = state.agents, stale {
      let clock = signal(agents, stale: true)
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 2) {
          clock
          Text("Stale").accessibilityHidden(true)
        }
        .fixedSize(horizontal: true, vertical: false)
        clock
      }
      .font(.caption2.bold())
    } else if let agents = state.agents {
      HStack(spacing: 2) {
        signal(agents, stale: false)
        Text(agents.compactCount)
          .monospacedDigit().accessibilityHidden(true)
      }
      .font(.caption2.bold())
    } else {
      Text("\(state.connectionCount)")
        .font(.caption2.bold())
        .accessibilityLabel(Text(state.sshSummary))
    }
  }

  private func signal(_ agents: ConnectionStatusAttributes.Agents, stale: Bool) -> some View {
    Image(systemName: stale ? "clock.badge.exclamationmark" : agents.symbol)
      .foregroundStyle(stale ? Color.yellow : agents.requests > 0 ? .orange : .green)
      .accessibilityLabel(Text(stale ? "Status out of date" : agents.headline))
  }

  @ViewBuilder
  private func age(_ date: Date) -> some View {
    if #available(iOS 18.0, *) {
      Text(.currentDate, format: .reference(to: date, maxFieldCount: 1))
    } else {
      Text("\(date, style: .relative) ago")
    }
  }

  private func summary(
    _ state: ConnectionStatusAttributes.ContentState, stale: Bool, inIsland: Bool = false
  ) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      if let agents = state.agents {
        HStack(spacing: 6) {
          signal(agents, stale: stale).accessibilityHidden(true)
          Text(state.headline(stale: stale)).font(.headline.bold())
        }
        if stale {
          HStack(spacing: 4) {
            Text("Last report")
            age(agents.observedAt)
          }
          .font(.subheadline)
          Text(agents.history)
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.82))
        } else {
          if agents.requests > 0 && agents.running > 0 {
            Text(inIsland ? "\(agents.running) running" : "\(agents.running) running · \(state.sshSummary)")
              .font(.subheadline)
          } else if !inIsland {
            Text(state.sshSummary).font(.subheadline)
          }
          HStack(spacing: 4) {
            Text("Last report")
            age(agents.observedAt)
          }
          .font(.caption)
          .foregroundStyle(.white.opacity(0.8))
        }
      } else {
        Text(state.sshSummary).font(.headline)
        Text("Last known SSH status").font(.caption).foregroundStyle(.white.opacity(0.8))
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
    .accessibilityHint(stale ? "Opens Connections to check current status" : "")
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
