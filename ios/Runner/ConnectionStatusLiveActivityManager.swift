import ActivityKit
import Foundation
import UIKit

@available(iOS 16.1, *)
@MainActor
final class ConnectionStatusLiveActivityManager {
  static let shared = ConnectionStatusLiveActivityManager(reconcile: reconcileActivities)

  static var isEnabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

  private var latestStatus: ConnectionStatusAttributes.ContentState?
  private var agents: ConnectionStatusAttributes.Agents?
  private var hideWhenBackgrounded = false
  private var isForeground = true
  private var isDirty = false
  private(set) var reconciliationTask: Task<Void, Never>?
  private let reconcile: @MainActor (ConnectionStatusAttributes.ContentState?, Bool) async -> Void

  init(
    reconcile: @escaping @MainActor (ConnectionStatusAttributes.ContentState?, Bool) async -> Void
  ) {
    self.reconcile = reconcile
  }

  func updateStatus(
    connectionCount: Int,
    connectedCount: Int
  ) {
    latestStatus = ConnectionStatusAttributes.ContentState(
      connectionCount: connectionCount,
      connectedCount: connectedCount
    )
    refreshPresentation()
  }

  func updateAgents(
    running: Int, requests: Int, tapId: UUID?, protect: Bool = false,
    observedAt: Date = Date()
  ) {
    hideWhenBackgrounded = protect
    agents = (!protect || isForeground) && (running > 0 || requests > 0)
      ? .init(running: running, requests: requests, tapId: tapId, observedAt: observedAt)
      : nil
    // SSH status and agent snapshots arrive independently. Only the SSH
    // owner can start an activity, including when a snapshot arrives first.
    if latestStatus != nil { refreshPresentation() }
  }

  func setForegroundState(isForeground: Bool) {
    self.isForeground = isForeground
    // Do not restore a protected report on sceneWillEnterForeground.
    // Dart must first evaluate auto-lock and publish a new observation.
    if !isForeground && hideWhenBackgrounded { agents = nil }
    refreshPresentation()
  }

  func stop() {
    agents = nil
    latestStatus = nil
    refreshPresentation()
  }

  private func refreshPresentation() {
    isDirty = true
    guard reconciliationTask == nil else { return }

    reconciliationTask = Task {
      // Calls made during an ActivityKit await only change the desired state.
      // Finish that operation before reconciling the newest state.
      while isDirty {
        isDirty = false
        var status = latestStatus.flatMap { $0.connectionCount > 0 ? $0 : nil }
        // An older queued SSH sample can arrive after a newer agent
        // observation. Suppress it while disconnected without discarding
        // the observation. A real stop or a zero agent report clears it.
        if let connected = status?.connectedCount, connected > 0 {
          status?.agents = agents
        }
        await reconcile(status, isForeground)
      }
      reconciliationTask = nil
    }
  }

  // A swipe dismissal lasts until the last SSH connection goes away.
  private static var presented = false

  private static func reconcileActivities(
    status: ConnectionStatusAttributes.ContentState?,
    canStartNewActivity: Bool
  ) async {
    let activities = Activity<ConnectionStatusAttributes>.activities
    guard let status, isEnabled else {
      presented = false
      for activity in activities {
        if #available(iOS 16.2, *) {
          await activity.end(nil, dismissalPolicy: .immediate)
        } else {
          await activity.end(using: nil, dismissalPolicy: .immediate)
        }
      }
      return
    }

    if let activity = activities.first {
      presented = true
      if #available(iOS 16.2, *) {
        guard activity.content.state != status else { return }
        await activity.update(ActivityContent(state: status, staleDate: status.agents?.staleDate))
      } else if activity.contentState != status {
        await activity.update(using: status)
      }
      return
    }

    guard !presented, canStartNewActivity,
      UIApplication.shared.applicationState == .active
    else { return }

    do {
      if #available(iOS 16.2, *) {
        _ = try Activity.request(
          attributes: ConnectionStatusAttributes(),
          content: ActivityContent(state: status, staleDate: status.agents?.staleDate),
          pushType: nil
        )
      } else {
        _ = try Activity.request(
          attributes: ConnectionStatusAttributes(),
          contentState: status,
          pushType: nil
        )
      }
      presented = true
    } catch {
      NSLog("Failed to start SSH live activity.")
    }
  }
}
