import XCTest
@testable import Runner

@available(iOS 16.1, *)
@MainActor
final class RunnerTests: XCTestCase {
  func testAgentsFollowSSHAndClearOnLockDisconnectAndStop() async throws {
    var statuses: [ConnectionStatusAttributes.ContentState?] = []
    let manager = ConnectionStatusLiveActivityManager { status, _ in statuses.append(status) }
    let id = UUID()
    manager.updateAgents(running: 2, requests: 1, tapId: id)
    XCTAssertNil(manager.reconciliationTask)
    manager.updateStatus(connectionCount: 2, connectedCount: 1)
    await manager.reconciliationTask?.value
    let first = try XCTUnwrap(statuses.last.flatMap { $0?.agents })
    XCTAssertEqual(first.running, 2)
    XCTAssertEqual(first.requests, 1)
    XCTAssertEqual(first.tapId, id)
    XCTAssertEqual(first.staleDate.timeIntervalSince(first.observedAt), 120)

    manager.setForegroundState(isForeground: false)
    manager.updateStatus(connectionCount: 2, connectedCount: 2)
    await manager.reconciliationTask?.value
    XCTAssertEqual(statuses.last.flatMap { $0?.agents }, first)

    manager.updateAgents(running: 0, requests: 0, tapId: nil)
    await manager.reconciliationTask?.value
    XCTAssertEqual(statuses.last.flatMap { $0?.connectedCount }, 2)
    XCTAssertNil(statuses.last.flatMap { $0?.agents })

    let observed = Date(timeIntervalSinceNow: -45)
    manager.updateAgents(running: 1, requests: 0, tapId: id, observedAt: observed)
    manager.updateStatus(connectionCount: 1, connectedCount: 0)
    await manager.reconciliationTask?.value
    XCTAssertNil(statuses.last.flatMap { $0?.agents })
    manager.updateStatus(connectionCount: 1, connectedCount: 1)
    await manager.reconciliationTask?.value
    XCTAssertEqual(statuses.last.flatMap { $0?.agents?.observedAt }, observed)
    manager.updateAgents(running: 1, requests: 0, tapId: id)
    manager.stop()
    await manager.reconciliationTask?.value
    XCTAssertNil(statuses.last.flatMap { $0 })
    manager.updateStatus(connectionCount: 1, connectedCount: 1)
    await manager.reconciliationTask?.value
    XCTAssertNil(statuses.last.flatMap { $0?.agents })
  }

  func testProtectedReportCannotReappearBeforeUnlock() async {
    var latest: ConnectionStatusAttributes.ContentState?
    let manager = ConnectionStatusLiveActivityManager { status, _ in latest = status }
    manager.updateStatus(connectionCount: 1, connectedCount: 1)
    manager.updateAgents(running: 1, requests: 1, tapId: UUID(), protect: true)
    await manager.reconciliationTask?.value
    XCTAssertNotNil(latest?.agents)
    manager.setForegroundState(isForeground: false)
    manager.updateAgents(running: 1, requests: 1, tapId: UUID(), protect: true)
    manager.setForegroundState(isForeground: true)
    await manager.reconciliationTask?.value
    XCTAssertEqual(latest?.connectedCount, 1)
    XCTAssertNil(latest?.agents)
  }

  func testAgentStatusDuringUpdateReconcilesOnlyLatestObservation() async {
    let activity = SuspendedActivity()
    let manager = ConnectionStatusLiveActivityManager(reconcile: activity.reconcile)
    manager.updateStatus(connectionCount: 1, connectedCount: 1)
    await fulfillment(of: [activity.started], timeout: 1)
    manager.updateAgents(running: 1, requests: 0, tapId: UUID())
    manager.setForegroundState(isForeground: false)
    manager.updateAgents(running: 0, requests: 2, tapId: nil)
    activity.resume()
    await manager.reconciliationTask?.value
    XCTAssertEqual(activity.requests.map { $0.canStartNewActivity }, [true, false])
    XCTAssertEqual(activity.status?.agents?.requests, 2)
    XCTAssertEqual(activity.maximumConcurrentOperations, 1)
  }

  func testActivityPresentationPrioritizesRequestsAndExpiresLinks() throws {
    var state = try JSONDecoder().decode(
      ConnectionStatusAttributes.ContentState.self,
      from: Data(#"{"connectionCount":2,"connectedCount":1}"#.utf8)
    )
    XCTAssertNil(state.agents)
    XCTAssertEqual(state.sshSummary, "1/2 SSH connected")
    XCTAssertNil(state.destination(stale: false))
    XCTAssertNil(state.destination(stale: true))
    let id = UUID()
    state.agents = .init(running: 2, requests: 1, tapId: id, observedAt: Date())
    let observed = try XCTUnwrap(state.agents?.observedAt)
    XCTAssertFalse(state.isExpired(at: observed))
    XCTAssertTrue(state.isExpired(at: observed.addingTimeInterval(120)))
    XCTAssertEqual(state.headline(stale: false), "1 request waiting")
    XCTAssertEqual(state.headline(stale: true), "Status out of date")
    XCTAssertEqual(state.agents?.history, "1 request · 2 running")
    XCTAssertEqual(state.agents?.compactCount, "1")
    XCTAssertEqual(
      state.destination(stale: false)?.absoluteString,
      "monkeyssh://activity?id=\(id.uuidString.lowercased())"
    )
    XCTAssertEqual(state.destination(stale: true)?.absoluteString, "monkeyssh://activity")
    state.agents = .init(running: 101, requests: 0, tapId: nil, observedAt: Date())
    XCTAssertEqual(state.agents?.headline, "101 agents running")
    XCTAssertEqual(state.agents?.compactCount, "99+")
    let data = try JSONEncoder().encode(state)
    XCTAssertLessThan(data.count, 4096)
    XCTAssertEqual(try JSONDecoder().decode(type(of: state), from: data), state)
  }

  func testUpdateThenStopBeforeWorkerStartsDoesNotCreateActivity() async {
    var statuses: [ConnectionStatusAttributes.ContentState?] = []
    let manager = ConnectionStatusLiveActivityManager { status, _ in
      statuses.append(status)
    }

    manager.updateStatus(connectionCount: 1, connectedCount: 1)
    manager.stop()
    await manager.reconciliationTask?.value

    XCTAssertEqual(statuses.count, 1)
    XCTAssertNil(statuses[0])
  }

  func testStopDuringUpdateEndsActivityAfterUpdateFinishes() async {
    let activity = SuspendedActivity()
    let manager = ConnectionStatusLiveActivityManager(reconcile: activity.reconcile)

    manager.updateStatus(connectionCount: 1, connectedCount: 1)
    await fulfillment(of: [activity.started], timeout: 1)
    manager.stop()
    activity.resume()
    await manager.reconciliationTask?.value

    XCTAssertEqual(activity.requests.count, 2)
    XCTAssertNil(activity.requests.last?.status)
    XCTAssertNil(activity.status)
    XCTAssertEqual(activity.maximumConcurrentOperations, 1)
  }

  func testUpdateDuringStopCreatesActivityAfterStopFinishes() async {
    let activity = SuspendedActivity()
    let manager = ConnectionStatusLiveActivityManager(reconcile: activity.reconcile)

    manager.stop()
    await fulfillment(of: [activity.started], timeout: 1)
    manager.updateStatus(connectionCount: 2, connectedCount: 1)
    activity.resume()
    await manager.reconciliationTask?.value

    XCTAssertEqual(activity.requests.count, 2)
    XCTAssertNil(activity.requests[0].status)
    XCTAssertEqual(activity.status?.connectionCount, 2)
    XCTAssertEqual(activity.status?.connectedCount, 1)
    XCTAssertEqual(activity.maximumConcurrentOperations, 1)
  }

  func testForegroundChangeDuringUpdateIsReconciled() async {
    let activity = SuspendedActivity()
    let manager = ConnectionStatusLiveActivityManager(reconcile: activity.reconcile)

    manager.updateStatus(connectionCount: 1, connectedCount: 1)
    await fulfillment(of: [activity.started], timeout: 1)
    manager.setForegroundState(isForeground: false)
    activity.resume()
    await manager.reconciliationTask?.value

    XCTAssertEqual(activity.requests.map { $0.canStartNewActivity }, [true, false])
    XCTAssertEqual(activity.status?.connectionCount, 1)
    XCTAssertEqual(activity.maximumConcurrentOperations, 1)
  }

  func testRepeatedUpdatesDuringOperationReconcileOnlyLatestStatus() async {
    let activity = SuspendedActivity()
    let manager = ConnectionStatusLiveActivityManager(reconcile: activity.reconcile)

    manager.updateStatus(connectionCount: 1, connectedCount: 1)
    await fulfillment(of: [activity.started], timeout: 1)
    manager.updateStatus(connectionCount: 2, connectedCount: 1)
    manager.updateStatus(connectionCount: 3, connectedCount: 2)
    manager.updateStatus(connectionCount: 4, connectedCount: 3)
    activity.resume()
    await manager.reconciliationTask?.value

    XCTAssertEqual(activity.requests.compactMap { $0.status?.connectionCount }, [1, 4])
    XCTAssertEqual(activity.status?.connectedCount, 3)
    XCTAssertEqual(activity.maximumConcurrentOperations, 1)

    // A clean worker must allow a later change to start reconciliation again.
    manager.updateStatus(connectionCount: 0, connectedCount: 0)
    await manager.reconciliationTask?.value
    XCTAssertEqual(activity.requests.count, 3)
    XCTAssertNil(activity.status)
  }

  func testBackgroundStateBeforeWorkerStartsPreventsCreation() async {
    let activity = SuspendedActivity()
    let manager = ConnectionStatusLiveActivityManager(reconcile: activity.reconcile)

    manager.updateStatus(connectionCount: 1, connectedCount: 1)
    manager.setForegroundState(isForeground: false)
    await fulfillment(of: [activity.started], timeout: 1)
    activity.resume()
    await manager.reconciliationTask?.value

    XCTAssertEqual(activity.requests.map { $0.canStartNewActivity }, [false])
    XCTAssertNil(activity.status)

    manager.setForegroundState(isForeground: true)
    await manager.reconciliationTask?.value
    XCTAssertEqual(activity.status?.connectionCount, 1)
  }
}

@available(iOS 16.1, *)
@MainActor
private final class SuspendedActivity {
  struct Request {
    let status: ConnectionStatusAttributes.ContentState?
    let canStartNewActivity: Bool
  }

  let started = XCTestExpectation(description: "First reconciliation suspended")
  private(set) var requests: [Request] = []
  private(set) var status: ConnectionStatusAttributes.ContentState?
  private(set) var maximumConcurrentOperations = 0
  private var concurrentOperations = 0
  private var continuation: CheckedContinuation<Void, Never>?

  func reconcile(
    status: ConnectionStatusAttributes.ContentState?,
    canStartNewActivity: Bool
  ) async {
    concurrentOperations += 1
    maximumConcurrentOperations = max(maximumConcurrentOperations, concurrentOperations)
    defer { concurrentOperations -= 1 }
    requests.append(Request(status: status, canStartNewActivity: canStartNewActivity))
    if requests.count == 1 {
      await withCheckedContinuation { continuation in
        self.continuation = continuation
        started.fulfill()
      }
    }
    if status == nil || self.status != nil || canStartNewActivity {
      self.status = status
    }
  }

  func resume() {
    continuation?.resume()
    continuation = nil
  }
}

final class LocationPromptQueueTests: XCTestCase {
  private var decided: String?
  private var authorizationRequests = 0
  private var appActive = true
  private var scheduled: [() -> Void] = []
  private var replies: [String] = []
  private var queue: LocationPromptQueue!

  override func setUp() {
    super.setUp()
    decided = nil
    authorizationRequests = 0
    appActive = true
    scheduled = []
    replies = []
    queue = LocationPromptQueue(
      decidedStatus: { [unowned self] in self.decided },
      requestAuthorization: { [unowned self] in self.authorizationRequests += 1 },
      schedule: { [unowned self] _, work in self.scheduled.append(work) },
      isAppActive: { [unowned self] in self.appActive }
    )
  }

  private func enqueue() {
    queue.enqueue { [unowned self] in self.replies.append($0) }
  }

  private func runScheduled() {
    let work = scheduled
    scheduled = []
    work.forEach { $0() }
  }

  func testDecisionSettlesEveryWaitingCaller() {
    enqueue()
    enqueue()
    decided = "granted"
    queue.authorizationDidChange()

    XCTAssertEqual(replies, ["granted", "granted"])
    XCTAssertEqual(authorizationRequests, 2)
    XCTAssertFalse(queue.isWaiting)
  }

  func testUndecidedCallbackKeepsCallersWaiting() {
    enqueue()
    queue.authorizationDidChange()

    XCTAssertEqual(replies, [])
    XCTAssertTrue(queue.isWaiting)
  }

  func testPromptClosedWithoutDecisionAnswersDeniedAndPromptsAgain() {
    enqueue()
    queue.appWillResignActive()
    queue.appDidBecomeActive()
    runScheduled()

    XCTAssertEqual(replies, ["denied"])
    XCTAssertFalse(queue.isWaiting)

    enqueue()
    XCTAssertEqual(authorizationRequests, 2)
    decided = "approximate"
    queue.authorizationDidChange()
    XCTAssertEqual(replies, ["denied", "approximate"])
  }

  func testDecisionDuringGraceIsReportedOnce() {
    enqueue()
    queue.appWillResignActive()
    queue.appDidBecomeActive()
    decided = "permanentlyDenied"
    queue.authorizationDidChange()
    runScheduled()

    XCTAssertEqual(replies, ["permanentlyDenied"])
  }

  func testDecisionReadAtTheEndOfGraceWins() {
    enqueue()
    queue.appWillResignActive()
    queue.appDidBecomeActive()
    decided = "granted"
    runScheduled()

    XCTAssertEqual(replies, ["granted"])
  }

  func testBecomingActiveWithoutLosingFocusSchedulesNothing() {
    enqueue()
    queue.appDidBecomeActive()

    XCTAssertTrue(scheduled.isEmpty)
    XCTAssertTrue(queue.isWaiting)
  }

  func testLosingFocusDuringGraceWaitsForTheDecision() {
    // A second alert (Local Network, or the location alert shown again) takes
    // focus before the grace ends; the check must not answer while it is up.
    enqueue()
    queue.appWillResignActive()
    queue.appDidBecomeActive()
    queue.appWillResignActive()
    runScheduled()

    XCTAssertEqual(replies, [])
    XCTAssertTrue(queue.isWaiting)

    decided = "granted"
    queue.authorizationDidChange()
    XCTAssertEqual(replies, ["granted"])
  }

  func testRequestWhileAnotherAlertIsUpDetectsAnUnansweredClose() {
    // Another system alert already holds focus, so the location alert queued
    // behind it causes no willResignActive. A home swipe closes both.
    appActive = false
    enqueue()
    appActive = true
    queue.appDidBecomeActive()
    runScheduled()

    XCTAssertEqual(replies, ["denied"])
    XCTAssertFalse(queue.isWaiting)
  }

  func testRequestWhileAnotherAlertIsUpWaitsWhileTheLocationAlertShows() {
    // The first alert is answered, then the location alert takes focus
    // before the grace ends.
    appActive = false
    enqueue()
    appActive = true
    queue.appDidBecomeActive()
    queue.appWillResignActive()
    runScheduled()

    XCTAssertEqual(replies, [])
    decided = "granted"
    queue.authorizationDidChange()
    XCTAssertEqual(replies, ["granted"])
  }

  func testCallerArrivingDuringGraceKeepsWaitingForTheNewPrompt() {
    enqueue()
    queue.appWillResignActive()
    queue.appDidBecomeActive()
    enqueue()
    runScheduled()

    XCTAssertEqual(replies, [])
    XCTAssertTrue(queue.isWaiting)
    XCTAssertEqual(authorizationRequests, 2)
  }
}
