import XCTest
@testable import Runner

@available(iOS 16.1, *)
@MainActor
final class RunnerTests: XCTestCase {
  func testLocalWorkAndRemoteEventDecodeIndependently() throws {
    let decoder = JSONDecoder()
    let local = try decoder.decode(
      ConnectionStatusAttributes.ContentState.self,
      from: Data(#"{"connectionCount":2,"connectedCount":1}"#.utf8)
    )
    XCTAssertNil(local.payload)
    XCTAssertNil(local.waitingCount)
    let remote = try decoder.decode(
      ConnectionStatusAttributes.ContentState.self,
      from: Data(#"{"payload":"ciphertext","updatedAt":1760000000}"#.utf8)
    )
    XCTAssertEqual(remote.payload, "ciphertext")
    XCTAssertEqual(remote.updatedAt, 1760000000)
    XCTAssertNil(remote.connectionCount)
  }

  func testWorkChangesWithoutChangingConnectionCount() async {
    var statuses: [ConnectionStatusAttributes.ContentState] = []
    let manager = ConnectionStatusLiveActivityManager { status, _ in
      if let status { statuses.append(status) }
    }
    manager.updateStatus(connectionCount: 1, connectedCount: 1, workingCount: 2, waitingCount: 1)
    await manager.reconciliationTask?.value
    manager.updateStatus(connectionCount: 1, connectedCount: 1)
    await manager.reconciliationTask?.value
    XCTAssertEqual(statuses.map(\.workingCount), [2, 0])
    XCTAssertEqual(statuses.map(\.waitingCount), [1, 0])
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

@MainActor
final class KeyboardPanelRefresherTests: XCTestCase {
  private let short = CGRect(x: 0, y: 420, width: 951, height: 249)
  private let banded = CGRect(x: 0, y: 383, width: 951, height: 286)
  private var reloads = 0

  private func post(_ name: Notification.Name, frame: CGRect? = nil) {
    NotificationCenter.default.post(
      name: name, object: nil,
      userInfo: frame.map { [UIResponder.keyboardFrameEndUserInfoKey: $0] }
    )
  }

  private func settle() async {
    try? await Task.sleep(nanoseconds: 80_000_000)
  }

  private func makeRefresher(
    reloading succeeds: Bool = true, reloadWindow: TimeInterval = 10
  ) -> KeyboardPanelRefresher {
    KeyboardPanelRefresher(delay: 0.02, reloadWindow: reloadWindow) { [weak self] _ in
      self?.reloads += 1
      return succeeds
    }
  }

  private final class RecordingInput: UITextView, UITextInputDelegate {
    var events: [String] = []

    override func reloadInputViews() { events.append("reload") }
    func selectionWillChange(_ textInput: UITextInput?) { events.append("will") }
    func selectionDidChange(_ textInput: UITextInput?) { events.append("did") }
    func textWillChange(_ textInput: UITextInput?) { events.append("text") }
    func textDidChange(_ textInput: UITextInput?) { events.append("text") }
    @available(iOS 18.4, *)
    func conversationContext(_ context: UIConversationContext?, didChange textInput: UITextInput?) {
    }
  }

  @available(iOS 27.0, *)
  func testFirstFrameRefreshesOnNextMainQueueTurnAndDebouncesLaterChanges() async {
    var refreshes: [Bool] = []
    let refresher = KeyboardPanelRefresher(delay: 60) { refreshSelection in
      refreshes.append(refreshSelection)
      return true
    }
    func drainQueue() async {
      await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
      }
    }

    post(UIResponder.keyboardDidShowNotification, frame: banded)
    post(UIResponder.keyboardDidChangeFrameNotification, frame: banded)
    XCTAssertTrue(refreshes.isEmpty)
    await drainQueue()
    XCTAssertEqual(refreshes, [true])

    post(UIResponder.keyboardDidChangeFrameNotification, frame: short)
    await drainQueue()
    XCTAssertEqual(refreshes, [true])

    post(UIResponder.keyboardDidHideNotification)
    post(UIResponder.keyboardDidShowNotification, frame: short)
    await drainQueue()
    XCTAssertEqual(refreshes, [true, true])
    withExtendedLifetime(refresher) {}
  }

  @available(iOS 27.0, *)
  func testRefreshesSelectionBeforeReloadingTheClipboardStrip() async {
    let input = RecordingInput()
    input.inputDelegate = input
    let refresher = KeyboardPanelRefresher(delay: 0.02) { refreshSelection in
      KeyboardPanelRefresher.reload(input, refreshSelection: refreshSelection)
    }

    post(UIResponder.keyboardDidShowNotification, frame: banded)
    await settle()
    XCTAssertEqual(input.events, ["will", "did", "reload"])
    XCTAssertTrue(input.text.isEmpty)

    // The corrected frame and the keyboard's size adjustments shouldn't
    // keep reporting selection changes while the user types.
    post(UIResponder.keyboardDidChangeFrameNotification, frame: short)
    await settle()
    XCTAssertEqual(input.events, ["will", "did", "reload", "reload"])

    // Typing can start before the first reload of the next presentation.
    post(UIResponder.keyboardDidHideNotification)
    input.text = "draft"
    input.selectedRange = NSRange(location: 2, length: 0)
    input.events = []
    post(UIResponder.keyboardDidShowNotification, frame: banded)
    await settle()
    XCTAssertEqual(input.events, ["will", "did", "reload"])
    XCTAssertEqual(input.text, "draft")
    XCTAssertEqual(input.selectedRange, NSRange(location: 2, length: 0))
    withExtendedLifetime(refresher) {}
  }

  func testSkipsSelectionRefreshForSecureInput() {
    let input = RecordingInput()
    input.isSecureTextEntry = true
    input.inputDelegate = input
    input.events = []
    XCTAssertTrue(KeyboardPanelRefresher.reload(input, refreshSelection: true))
    XCTAssertEqual(input.events, ["reload"])
  }

  func testReloadsOncePerSettledFrameAndNotForItsOwnNotifications() async {
    let refresher = makeRefresher()
    post(UIResponder.keyboardDidShowNotification, frame: short)
    post(UIResponder.keyboardDidChangeFrameNotification, frame: banded)
    await settle()
    XCTAssertEqual(reloads, 1)

    // The reload announces the frame it started from, then the corrected one.
    post(UIResponder.keyboardDidChangeFrameNotification, frame: banded)
    await settle()
    XCTAssertEqual(reloads, 1)
    post(UIResponder.keyboardDidChangeFrameNotification, frame: short)
    await settle()
    post(UIResponder.keyboardDidShowNotification, frame: short)
    await settle()
    XCTAssertEqual(reloads, 2)
    withExtendedLifetime(refresher) {}
  }

  func testInputModeChangeAndActivationReloadAnUnchangedFrame() async {
    let refresher = makeRefresher()
    post(UIResponder.keyboardDidShowNotification, frame: banded)
    await settle()
    post(UITextInputMode.currentInputModeDidChangeNotification)
    await settle()
    post(UIApplication.didBecomeActiveNotification)
    await settle()
    XCTAssertEqual(reloads, 3)
    withExtendedLifetime(refresher) {}
  }

  func testDoesNothingWithoutAKeyboard() async {
    let refresher = makeRefresher()
    post(UIApplication.didBecomeActiveNotification)
    await settle()
    post(UIResponder.keyboardDidShowNotification, frame: banded)
    post(UIResponder.keyboardDidHideNotification)
    await settle()
    post(UITextInputMode.currentInputModeDidChangeNotification)
    await settle()
    XCTAssertEqual(reloads, 0)
    withExtendedLifetime(refresher) {}
  }

  func testSkippedReloadIsRetriedForTheSameFrame() async {
    let refresher = makeRefresher(reloading: false)
    post(UIResponder.keyboardDidShowNotification, frame: banded)
    await settle()
    post(UIResponder.keyboardDidChangeFrameNotification, frame: banded)
    await settle()
    XCTAssertEqual(reloads, 2)
    withExtendedLifetime(refresher) {}
  }

  func testPostponesReloadsForAKeyboardThatKeepsResizing() async {
    let refresher = makeRefresher(reloadWindow: 1.5)
    for step in 0..<(KeyboardPanelRefresher.maxReloads + 3) {
      post(
        UIResponder.keyboardDidChangeFrameNotification,
        frame: short.insetBy(dx: 0, dy: CGFloat(step))
      )
      await settle()
    }
    XCTAssertEqual(reloads, KeyboardPanelRefresher.maxReloads)

    // The last frame is still pending, so it reloads once the window passes.
    try? await Task.sleep(nanoseconds: 1_600_000_000)
    XCTAssertEqual(reloads, KeyboardPanelRefresher.maxReloads + 1)
    withExtendedLifetime(refresher) {}
  }
}
