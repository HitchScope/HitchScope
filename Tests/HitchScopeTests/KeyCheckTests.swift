import XCTest

@testable import HitchScope

final class KeyCheckTests: XCTestCase {
  private var directory: URL!
  private var suiteName: String!
  private var defaults: UserDefaults!

  override func setUp() {
    super.setUp()
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("KeyCheckTests-\(UUID().uuidString)", isDirectory: true)
    suiteName = "KeyCheckTests-\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suiteName)
    StubURLProtocol.capturedRequests = []
    StubURLProtocol.handler = nil
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: directory)
    defaults.removePersistentDomain(forName: suiteName)
    StubURLProtocol.handler = nil
    super.tearDown()
  }

  private func stubbedSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: config)
  }

  private func runtime(apiKey: String = "key", now: Date = Date()) async -> HitchScopeRuntime {
    let runtime = HitchScopeRuntime(
      outboxDirectory: directory, baseURL: URL(string: "https://example.com")!,
      session: stubbedSession(), defaults: UserDefaults(suiteName: suiteName)!, now: { now })
    await runtime.setAPIKeyForTesting(apiKey)
    return runtime
  }

  private static let accepted = #"{"ok": true, "appId": "app_1", "appName": "Sample App"}"#
    .data(using: .utf8)!

  func testAcceptedKeyLogsTheAppName() async {
    StubURLProtocol.handler = { _ in (200, Self.accepted) }
    let runtime = await runtime()

    let result = await runtime.checkAPIKeyIfDue()

    XCTAssertEqual(result, .accepted(appName: "Sample App"))
    let message = await runtime.lastKeyCheckMessage
    XCTAssertEqual(message, "API key accepted for Sample App")
    let request = StubURLProtocol.capturedRequests.first
    XCTAssertEqual(request?.httpMethod, "GET")
    XCTAssertEqual(request?.url?.path, "/v1/ingest/check")
    XCTAssertEqual(request?.value(forHTTPHeaderField: "x-api-key"), "key")
  }

  func testRejectedKeyLogsRejected() async {
    StubURLProtocol.handler = { _ in (401, Data()) }
    let runtime = await runtime(apiKey: "secret-key")

    let result = await runtime.checkAPIKeyIfDue()

    XCTAssertEqual(result, .rejected)
    let message = await runtime.lastKeyCheckMessage
    XCTAssertEqual(message, "API key rejected (401): check the key in Settings → Apps")
    XCTAssertFalse(message?.contains("secret-key") ?? true, "never logs the key")
    XCTAssertEqual(StubURLProtocol.capturedRequests.count, 1, "never retried")
  }

  func testOfflineLogsSkippedAndChecksAgainNextLaunch() async {
    // No handler: the stub fails the request like a network error.
    let runtime = await runtime()

    let result = await runtime.checkAPIKeyIfDue()

    XCTAssertEqual(result, .offline)
    let message = await runtime.lastKeyCheckMessage
    XCTAssertEqual(message, "key check skipped (offline)")
    XCTAssertEqual(StubURLProtocol.capturedRequests.count, 1, "never retried")
    let pending = await runtime.pendingBatchCount
    XCTAssertEqual(pending, 0, "the check isn't written to the outbox")

    StubURLProtocol.handler = { _ in (200, Self.accepted) }
    let nextLaunch = await self.runtime()
    let next = await nextLaunch.checkAPIKeyIfDue()
    XCTAssertEqual(next, .accepted(appName: "Sample App"))
  }

  func testSecondLaunchWithin24HoursSendsNothing() async {
    StubURLProtocol.handler = { _ in (200, Self.accepted) }
    let launch = Date()
    _ = await runtime(now: launch).checkAPIKeyIfDue()
    XCTAssertEqual(StubURLProtocol.capturedRequests.count, 1)

    let second = await runtime(now: launch.addingTimeInterval(23 * 60 * 60)).checkAPIKeyIfDue()

    XCTAssertNil(second)
    XCTAssertEqual(StubURLProtocol.capturedRequests.count, 1)
  }

  func testLaunchAfter24HoursChecksAgain() async {
    StubURLProtocol.handler = { _ in (200, Self.accepted) }
    let launch = Date()
    _ = await runtime(now: launch).checkAPIKeyIfDue()

    let later = await runtime(now: launch.addingTimeInterval(25 * 60 * 60)).checkAPIKeyIfDue()

    XCTAssertEqual(later, .accepted(appName: "Sample App"))
    XCTAssertEqual(StubURLProtocol.capturedRequests.count, 2)
  }

  func testChangedKeyIsCheckedStraightAway() async {
    StubURLProtocol.handler = { _ in (401, Data()) }
    _ = await runtime(apiKey: "wrong-key").checkAPIKeyIfDue()

    StubURLProtocol.handler = { _ in (200, Self.accepted) }
    let fixed = await runtime(apiKey: "right-key").checkAPIKeyIfDue()

    XCTAssertEqual(fixed, .accepted(appName: "Sample App"))
    XCTAssertEqual(StubURLProtocol.capturedRequests.count, 2)
    let stored = defaults.dictionaryRepresentation().values.compactMap { $0 as? String }
    XCTAssertFalse(stored.contains("right-key"), "stores a fingerprint, not the key")
  }

  func testServerErrorIsSkippedAndNotRecorded() async {
    StubURLProtocol.handler = { _ in (503, Data()) }
    let first = await runtime().checkAPIKeyIfDue()
    XCTAssertEqual(first, .unexpectedStatus(503))

    StubURLProtocol.handler = { _ in (200, Self.accepted) }
    let second = await runtime().checkAPIKeyIfDue()
    XCTAssertEqual(second, .accepted(appName: "Sample App"))
  }
}
