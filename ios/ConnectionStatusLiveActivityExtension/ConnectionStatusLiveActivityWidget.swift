import ActivityKit
import SwiftUI
import UIKit
import WidgetKit

@available(iOS 16.1, *)
struct ConnectionStatusLiveActivityWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: ConnectionStatusAttributes.self) { context in
      let stale = isStale(context)
      HStack(spacing: 12) {
        monkeyLogo(size: 32)
        summary(context.state, stale: stale)
      }
      .padding()
      .foregroundStyle(.white)
      .activityBackgroundTint(Color.black)
      .activitySystemActionForegroundColor(Color.green)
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
          if let agents = context.state.agents {
            signal(agents, stale: stale)
          } else {
            Text("SSH").font(.caption)
          }
        }
        DynamicIslandExpandedRegion(.bottom) {
          summary(context.state, stale: stale)
        }
      } compactLeading: {
        monkeyLogo(size: 22, style: .dynamicIsland, accessibilityLabel: "MonkeySSH")
      } compactTrailing: {
        if let agents = context.state.agents {
          HStack(spacing: 2) {
            signal(agents, stale: stale)
            if !stale {
              Text(agents.compactCount).monospacedDigit().accessibilityHidden(true)
            }
          }
          .font(.caption2.bold())
        } else {
          Text("\(context.state.connectionCount)")
            .font(.caption2.bold())
            .accessibilityLabel(Text(context.state.sshSummary))
        }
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
    if #available(iOS 16.2, *) { return context.isStale }
    // 16.1 cannot schedule a stale transition. Always render a dated snapshot.
    return context.state.agents != nil
  }

  private func signal(_ agents: ConnectionStatusAttributes.Agents, stale: Bool) -> some View {
    Image(systemName: stale ? "clock" : agents.symbol)
      .foregroundStyle(stale ? Color.secondary : agents.requests > 0 ? .orange : .green)
      .accessibilityLabel(Text(stale ? "Agent status out of date" : agents.headline))
  }

  private func summary(
    _ state: ConnectionStatusAttributes.ContentState, stale: Bool
  ) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      if let agents = state.agents {
        HStack(spacing: 5) {
          signal(agents, stale: stale).accessibilityHidden(true)
          Text(agents.headline).font(.headline)
        }
        HStack(spacing: 6) {
          if agents.requests > 0 && agents.running > 0 {
            Text("\(agents.running) running ·")
          }
          Text(state.sshSummary)
        }
        .font(.subheadline)
        HStack(spacing: 4) {
          Text(stale ? "Out of date · Last report" : "Last report")
          Text(agents.observedAt, style: .relative)
          Text("ago")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
      } else {
        Text(state.sshSummary).font(.headline)
        Text("Last known SSH status").font(.caption).foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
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
