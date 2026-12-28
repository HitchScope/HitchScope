import XCTest

@testable import HitchScope

final class CommandQueueTests: XCTestCase {
  private static let screen = "com.hitchscope.tests.screen"
  private static let tab = "com.hitchscope.tests.tab"

  private var directory: URL!
  private var suiteName: String!

  override func setUp() {
    super.setUp()
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("CommandQueueTests-\(UUID().uuidString)", isDirectory: true)
    suiteName = "CommandQueueTests-\(UUID().uuidString)"
    StubURLProtocol.capturedRequests = []
    StubURLProtocol.handler = { _ in (200, #"{"ok": true}"#.data(using: .utf8)!) }
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: directory)
    UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    StubURLProtocol.handler = nil
    super.tearDown()
  }

  private func runtime() async -> HitchScopeRuntime {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    let runtime = HitchScopeRuntime(
      outboxDirectory: directory, baseURL: URL(string: "https://example.com")!,
      session: URLSession(configuration: config), defaults: UserDefaults(suiteName: suiteName)!)
    await runtime.recordAppliedStatesForTesting()
    return runtime
  }

  func testReportStateStraightAfterConfigureIsAccepted() async {
    let runtime = await runtime()
    let queue = CommandQueue(runtime: runtime)

    queue.send(.configure(apiKey: "key", trackedStates: [Self.screen]))
    queue.send(
      .reportState(domain: Self.screen, label: "Home", stableMetadata: [:], volatileMetadata: [:]))
    await queue.waitUntilApplied()

    let reason = await runtime.lastRejectionReason
    XCTAssertNil(reason)
    let log = await runtime.appliedStateLog
    XCTAssertEqual(log, ["\(Self.screen)=Home"])
  }

  func testRapidTransitionsAreAppliedInCallOrder() async {
    let runtime = await runtime()
    let queue = CommandQueue(runtime: runtime)
    var expected: [String] = []

    queue.send(.configure(apiKey: "key", trackedStates: [Self.screen, Self.tab]))
    for index in 0..<300 {
      let domain = index.isMultiple(of: 3) ? Self.tab : Self.screen
      let label: String? = index.isMultiple(of: 7) ? nil : "S\(index)"
      queue.send(
        .reportState(domain: domain, label: label, stableMetadata: [:], volatileMetadata: [:]))
      if index.isMultiple(of: 5) {
        queue.send(.updateVolatileMetadata(domain: domain, metadata: ["step": .integer(index)]))
      }
      expected.append("\(domain)=\(label ?? "nil")")
    }
    await queue.waitUntilApplied()

    let log = await runtime.appliedStateLog
    XCTAssertEqual(log, expected)
  }

  func testSecondConfigureStillHasNoEffect() async {
    let runtime = await runtime()
    let queue = CommandQueue(runtime: runtime)

    queue.send(.configure(apiKey: "key", trackedStates: [Self.screen]))
    queue.send(.configure(apiKey: "other", trackedStates: [Self.tab]))
    queue.send(
      .reportState(domain: Self.tab, label: "Feed", stableMetadata: [:], volatileMetadata: [:]))
    await queue.waitUntilApplied()

    let reason = await runtime.lastRejectionReason
    XCTAssertEqual(reason, "undeclaredDomain")
  }
}
