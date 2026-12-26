import ActivityKit
import Foundation

@available(iOS 16.1, *)
@MainActor
final class ConnectionStatusLiveActivityManager {
  static let shared = ConnectionStatusLiveActivityManager()

  private typealias SSHActivity = Activity<ConnectionStatusAttributes>
  private var pushEnabled = false
  private var pushRequestFailed = false
  private var observingID: String?
  private var tokenTask: Task<Void, Never>?
  private var stateTask: Task<Void, Never>?
  var tokenChanged: ((String?) -> Void)?

  func setPushEnabled(_ enabled: Bool) {
    guard pushEnabled != enabled else { return }
    pushEnabled = enabled
    pushRequestFailed = false
    if latestStatus != nil { refreshPresentation() }
  }

  private var latestStatus: ConnectionStatusAttributes.ContentState?
  private var isForeground = true
  private var isDirty = false
  private var pendingClear: String?
  private(set) var reconciliationTask: Task<Void, Never>?
  private let reconcile: (@MainActor (ConnectionStatusAttributes.ContentState?, Bool) async -> Void)?

  init(
    reconcile: (@MainActor (ConnectionStatusAttributes.ContentState?, Bool) async -> Void)? = nil
  ) {
    self.reconcile = reconcile
  }

  func updateStatus(
    connectionCount: Int,
    connectedCount: Int,
    workingCount: Int = 0,
    waitingCount: Int = 0
  ) {
    latestStatus = ConnectionStatusAttributes.ContentState(
      connectionCount: connectionCount,
      connectedCount: connectedCount,
      workingCount: workingCount,
      waitingCount: waitingCount
    )
    refreshPresentation()
  }

  func setForegroundState(isForeground: Bool) {
    if isForeground && !self.isForeground { pushRequestFailed = false }
    self.isForeground = isForeground
    refreshPresentation()
  }

  func stop() {
    pendingClear = nil
    latestStatus = nil
    refreshPresentation()
  }

  // Use the same window and event-time check as Notification Center. A
  // silent close for another window must not dismiss the latest event.
  func clearEvent(_ payload: String, context: PushNotificationContext) async -> Bool {
    // A queued stop owns dismissal even if a clear reaches us first.
    if latestStatus == nil && reconciliationTask != nil { return false }
    guard let activity = SSHActivity.activities.first,
      let current = activity.contentState.payload
    else { return false }
    let candidate = DeliveredNotificationCandidate(
      id: activity.id, pushPayload: current, localPayload: nil
    )
    guard !PushNotificationClear.matchingIdentifiers(
      clearPayload: payload, context: context, delivered: [candidate]
    ).isEmpty, activity.contentState.payload == current else { return false }
    pendingClear = current
    refreshPresentation()
    await reconciliationTask?.value
    return true
  }

  private func refreshPresentation() {
    isDirty = true
    guard reconciliationTask == nil else { return }

    reconciliationTask = Task {
      // Calls made during an ActivityKit await only change the desired state.
      // Finish that operation before reconciling the newest state.
      while isDirty {
        isDirty = false
        let status = latestStatus.flatMap { ($0.connectionCount ?? 0) > 0 ? $0 : nil }
        if let reconcile {
          await reconcile(status, isForeground)
        } else {
          await reconcileActivities(status: status, canStartNewActivity: isForeground)
        }
      }
      reconciliationTask = nil
    }
  }

  private func observe(_ activity: SSHActivity?) {
    guard observingID != activity?.id else { return }
    tokenTask?.cancel()
    stateTask?.cancel()
    observingID = activity?.id
    tokenChanged?(nil)
    guard let activity else { return }
    tokenTask = Task { [weak self] in
      // A restored activity may already have received its first token.
      if let token = activity.pushToken, !Task.isCancelled {
        self?.report(token)
      }
      for await token in activity.pushTokenUpdates {
        guard !Task.isCancelled else { return }
        self?.report(token)
      }
    }
    stateTask = Task { [weak self] in
      for await state in activity.activityStateUpdates {
        guard !Task.isCancelled else { return }
        if state == .ended || state == .dismissed {
          self?.observe(nil)
          return
        }
      }
    }
  }

  private func report(_ token: Data) {
    guard pushEnabled else { return }
    tokenChanged?(token.map { String(format: "%02x", $0) }.joined())
  }

  private func reconcileActivities(
    status: ConnectionStatusAttributes.ContentState?,
    canStartNewActivity: Bool
  ) async {
    let clearing = pendingClear
    pendingClear = nil
    guard let status else {
      // A silent push can wake a cold app with no local snapshot yet.
      if let clearing, let activity = SSHActivity.activities.first {
        if activity.contentState.payload == clearing {
          await activity.update(using: ConnectionStatusAttributes.ContentState())
        }
        return
      }
      observe(nil)
      for activity in SSHActivity.activities {
        await activity.end(using: nil, dismissalPolicy: .immediate)
      }
      return
    }
    guard ActivityAuthorizationInfo().areActivitiesEnabled else {
      NSLog("Skipping SSH live activity because Live Activities are disabled.")
      return
    }

    // A failed token request must not churn the fallback on every status
    // change. Retry once the app comes to the foreground again.
    let wantsPush = pushEnabled && !pushRequestFailed
    if let activity = SSHActivity.activities.first {
      let receivesPush = activity.attributes.receivesPush == true
      if receivesPush == wantsPush || (!canStartNewActivity && !receivesPush) {
        if receivesPush { observe(activity) }
        // A background lifecycle callback must not wipe a newer push.
        let current = activity.contentState
        let restoreLocal = current.payload == nil || current.payload == clearing || canStartNewActivity
        if current != status && restoreLocal {
          await activity.update(using: status)
        }
        return
      }
      // Opt-out ends the token even when we can't start a replacement yet.
      observe(nil)
      await activity.end(using: nil, dismissalPolicy: .immediate)
    }

    guard canStartNewActivity else {
      NSLog(
        "Skipping SSH live activity request because the app is not foregrounded."
      )
      return
    }

    if wantsPush {
      do {
        let activity = try SSHActivity.request(
          attributes: ConnectionStatusAttributes(receivesPush: true),
          contentState: status,
          pushType: .token
        )
        observe(activity)
        return
      } catch {
        pushRequestFailed = true
        NSLog("SSH Live Activity push unavailable. Using local status.")
      }
    }
    do {
      _ = try SSHActivity.request(
        attributes: ConnectionStatusAttributes(),
        contentState: status,
        pushType: nil
      )
    } catch {
      NSLog("Could not start SSH Live Activity.")
    }
  }
}
