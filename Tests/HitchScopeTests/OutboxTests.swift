import XCTest

@testable import HitchScope

final class OutboxTests: XCTestCase {
  private var directory: URL!

  override func setUp() {
    super.setUp()
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("OutboxTests-\(UUID().uuidString)", isDirectory: true)
    StubURLProtocol.capturedRequests = []
    StubURLProtocol.handler = nil
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: directory)
    StubURLProtocol.handler = nil
    super.tearDown()
  }

  private func stubbedSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: config)
  }

  private func runtime() -> HitchScopeRuntime {
    HitchScopeRuntime(
      outboxDirectory: directory, baseURL: URL(string: "https://example.com")!,
      session: stubbedSession(), retryDelays: [.milliseconds(10), .milliseconds(10)])
  }

  private func sampleEvent() -> IngestEvent {
    IngestEvent(type: .hang, states: [], occurredAt: Date(), payload: ["durationMs": .int(1200)])
  }

  private func batch(createdAt: Date, events: Int = 1) -> OutboxBatch {
    OutboxBatch(
      createdAt: createdAt, appVersion: "1.0", osVersion: "27.0", deviceModel: "iPhone",
      payload: .events((0..<events).map { _ in sampleEvent() }))
  }

  private func filesOnDisk() -> [URL] {
    (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))
      ?? []
  }

  private static let accepted = #"{"accepted": 1}"#.data(using: .utf8)!

  // MARK: - Outbox

  func testBatchIsWrittenToDiskAndExcludedFromBackup() throws {
    let outbox = Outbox(directory: directory)
    outbox.add(batch(createdAt: Date()))

    XCTAssertEqual(filesOnDisk().count, 1)
    let values = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
    XCTAssertEqual(values.isExcludedFromBackup, true)
  }

  func testCapDropsOldestBatchFirst() {
    let size = (try? JSONEncoder().encode(batch(createdAt: Date())).count) ?? 0
    // Room for two batches, not three.
    let outbox = Outbox(directory: directory, maxBytes: size * 2 + size / 2)
    let now = Date()
    outbox.add(batch(createdAt: now.addingTimeInterval(-30)))
    outbox.add(batch(createdAt: now.addingTimeInterval(-20)))
    outbox.add(batch(createdAt: now.addingTimeInterval(-10)))

    XCTAssertEqual(
      outbox.entries.map(\.batch.createdAt),
      [now.addingTimeInterval(-20), now.addingTimeInterval(-10)])
    XCTAssertEqual(filesOnDisk().count, 2)
  }

  func testBatchesOlderThanSevenDaysAreDroppedOnLoad() {
    let now = Date()
    let writer = Outbox(directory: directory, now: { now })
    writer.add(batch(createdAt: now.addingTimeInterval(-8 * 24 * 60 * 60)))
    writer.add(batch(createdAt: now.addingTimeInterval(-6 * 24 * 60 * 60)))
    XCTAssertEqual(filesOnDisk().count, 1, "the 8-day-old batch is dropped as soon as it's added")

    let later = Outbox(directory: directory, now: { now.addingTimeInterval(2 * 24 * 60 * 60) })
    XCTAssertTrue(later.entries.isEmpty, "the 6-day-old batch is 8 days old two days later")
    XCTAssertTrue(filesOnDisk().isEmpty)
  }

  func testPartialSendKeepsOnlyTheUnsentSuffix() {
    let outbox = Outbox(directory: directory)
    outbox.add(batch(createdAt: Date(), events: 3))
    let id = outbox.entries[0].id

    outbox.markSent(2, of: id)
    XCTAssertEqual(Outbox(directory: directory).entries.first?.batch.count, 1)

    outbox.markSent(1, of: id)
    XCTAssertTrue(outbox.entries.isEmpty)
    XCTAssertTrue(filesOnDisk().isEmpty)
  }

  /// A retry after relaunch resends the IDs made when the report arrived,
  /// so the server can drop the duplicate, and the same development-build and
  /// multiple-versions flags.
  func testReportAndEventIdsSurviveTheRoundTripToDisk() throws {
    var event = sampleEvent()
    event.eventId = "E1A3C1B4-0D6C-4C59-9D3C-2E54B3B0A001"
    var metric = MetricAggregateMapper.map(
      MetricAggregateSummary(
        states: [], windowStart: Date(), windowEnd: Date(), kind: .peakMemory(megabytes: 100),
        includesMultipleApplicationVersions: true),
      isDevelopmentBuild: true)
    metric.reportId = "7F0C2D9E-5B1A-4E8F-A1D2-3C4B5A6F7E80"
    metric.reportIndex = 3

    let outbox = Outbox(directory: directory)
    outbox.add(
      OutboxBatch(
        createdAt: Date(), appVersion: "1.0", osVersion: "27.0", deviceModel: "iPhone",
        payload: .events([event])))
    outbox.add(
      OutboxBatch(
        createdAt: Date().addingTimeInterval(1), appVersion: "1.0", osVersion: "27.0",
        deviceModel: "iPhone", payload: .metrics([metric])))

    let reloaded = Outbox(directory: directory).entries.map(\.batch.payload)
    XCTAssertEqual(reloaded.count, 2)
    for payload in reloaded {
      switch payload {
      case .events(let events):
        XCTAssertEqual(events.map(\.eventId), [event.eventId])
      case .metrics(let metrics):
        XCTAssertEqual(metrics.map(\.reportId), [metric.reportId])
        XCTAssertEqual(metrics.map(\.reportIndex), [3])
        XCTAssertEqual(metrics.first?.raw["isDevelopmentBuild"], .bool(true))
        XCTAssertEqual(metrics.first?.raw["includesMultipleApplicationVersions"], .bool(true))
      }
    }
  }

  // MARK: - Delivery through HitchScopeRuntime

  private func sampleMetric() -> MetricAggregateIngestEvent {
    MetricAggregateMapper.map(
      MetricAggregateSummary(
        states: [], windowStart: Date(), windowEnd: Date(), kind: .peakMemory(megabytes: 100)))
  }

  /// The first request's top-level JSON. URLProtocol sees the body as a stream.
  private static func firstRequestBody() -> [String: Any] {
    guard let request = StubURLProtocol.capturedRequests.first else { return [:] }
    var data = request.httpBody ?? Data()
    if let stream = request.httpBodyStream {
      stream.open()
      defer { stream.close() }
      var buffer = [UInt8](repeating: 0, count: 4096)
      while stream.hasBytesAvailable {
        let read = stream.read(&buffer, maxLength: buffer.count)
        guard read > 0 else { break }
        data.append(buffer, count: read)
      }
    }
    return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
  }

  func testMetricUploadCarriesTheSDKVersion() async {
    StubURLProtocol.handler = { _ in (201, Self.accepted) }
    let runtime = runtime()
    await runtime.setAPIKeyForTesting("key")

    await runtime.enqueueMetrics([sampleMetric()])
    await runtime.waitForFlushForTesting()

    let body = Self.firstRequestBody()
    XCTAssertEqual(body["sdkVersion"] as? String, HitchScope.version)
    XCTAssertEqual((body["metrics"] as? [Any])?.count, 1)
  }

  /// A batch saved by an SDK older than the field has no `sdkVersion` on
  /// disk (nor `includesMultipleApplicationVersions` in its metrics' `raw`).
  /// It still loads and sends, just without one.
  func testBatchSavedBeforeTheSDKVersionFieldStillSends() async throws {
    Outbox(directory: directory).add(
      OutboxBatch(
        createdAt: Date(), appVersion: "1.0", osVersion: "27.0", deviceModel: "iPhone",
        payload: .metrics([sampleMetric()])))
    let saved = try String(contentsOf: XCTUnwrap(filesOnDisk().first), encoding: .utf8)
    XCTAssertFalse(saved.contains("sdkVersion"), "saved in the pre-field shape")
    XCTAssertFalse(saved.contains("includesMultipleApplicationVersions"))

    StubURLProtocol.handler = { _ in (201, Self.accepted) }
    let relaunched = runtime()
    await relaunched.setAPIKeyForTesting("key")
    await relaunched.flush()

    let body = Self.firstRequestBody()
    XCTAssertEqual((body["metrics"] as? [Any])?.count, 1)
    XCTAssertNil(body["sdkVersion"])
    XCTAssertTrue(filesOnDisk().isEmpty)
  }

  func testUnsentBatchSurvivesRelaunch() async {
    StubURLProtocol.handler = { _ in (503, Data()) }
    let first = runtime()
    await first.setAPIKeyForTesting("key")
    await first.enqueue(sampleEvent())
    await first.waitForFlushForTesting()
    // Let the backoff run out, as if the app quit while the server slept.
    while await first.hasScheduledRetry {
      await first.waitForScheduledRetryForTesting()
    }
    let firstPending = await first.pendingBatchCount
    XCTAssertEqual(firstPending, 1)
    XCTAssertEqual(filesOnDisk().count, 1)

    var accepted = 0
    StubURLProtocol.handler = { _ in
      accepted += 1
      return (201, Self.accepted)
    }
    let relaunched = runtime()
    let loaded = await relaunched.pendingBatchCount
    XCTAssertEqual(loaded, 1, "the new process loads the batch from disk")
    await relaunched.setAPIKeyForTesting("key")
    await relaunched.flush()

    XCTAssertEqual(accepted, 1)
    let relaunchedPending = await relaunched.pendingBatchCount
    XCTAssertEqual(relaunchedPending, 0)
    XCTAssertTrue(filesOnDisk().isEmpty)
  }

  func testServerErrorThenSuccessSendsExactlyOnce() async {
    var calls = 0
    var accepted = 0
    StubURLProtocol.handler = { _ in
      calls += 1
      // The first try and the immediate retry fail; the backoff retry lands.
      guard calls > 2 else { return (500, Data()) }
      accepted += 1
      return (201, Self.accepted)
    }
    let runtime = runtime()
    await runtime.setAPIKeyForTesting("key")

    await runtime.enqueue(sampleEvent())
    await runtime.waitForFlushForTesting()
    XCTAssertEqual(calls, 2)
    let retryScheduled = await runtime.hasScheduledRetry
    XCTAssertTrue(retryScheduled)

    await runtime.waitForScheduledRetryForTesting()
    // A later flush (next event, foreground) has nothing left to resend.
    await runtime.appDidBecomeActive()

    XCTAssertEqual(calls, 3)
    XCTAssertEqual(accepted, 1)
    let pending = await runtime.pendingBatchCount
    XCTAssertEqual(pending, 0)
    let stillScheduled = await runtime.hasScheduledRetry
    XCTAssertFalse(stillScheduled)
    XCTAssertTrue(filesOnDisk().isEmpty)
  }

  func testInvalidAPIKeyIsNotRetriedButStaysOnDisk() async {
    var calls = 0
    StubURLProtocol.handler = { _ in
      calls += 1
      return (401, Data())
    }
    let runtime = runtime()
    await runtime.setAPIKeyForTesting("bad-key")

    await runtime.enqueue(sampleEvent())
    await runtime.waitForFlushForTesting()

    XCTAssertEqual(calls, 1, "401 is neither retried immediately nor scheduled")
    let retryScheduled = await runtime.hasScheduledRetry
    XCTAssertFalse(retryScheduled)
    XCTAssertEqual(filesOnDisk().count, 1, "kept for a later launch")
  }

  func testUnfixableClientErrorDropsTheBatch() async {
    var calls = 0
    StubURLProtocol.handler = { _ in
      calls += 1
      return (400, Data())
    }
    let runtime = runtime()
    await runtime.setAPIKeyForTesting("key")

    await runtime.enqueue(sampleEvent())
    await runtime.waitForFlushForTesting()

    XCTAssertEqual(calls, 1)
    let retryScheduled = await runtime.hasScheduledRetry
    XCTAssertFalse(retryScheduled)
    XCTAssertTrue(filesOnDisk().isEmpty)
  }

  /// A 403 or 404 can come from a proxy or a suspended host rather than the
  /// API, so the batch is kept and the backoff retries it.
  func testForbiddenAndNotFoundKeepTheBatch() async {
    // Each pass ends with the outbox empty again, ready for the next.
    for status in [403, 404] {
      var calls = 0
      StubURLProtocol.handler = { _ in
        calls += 1
        return (status, Data())
      }
      let runtime = runtime()
      await runtime.setAPIKeyForTesting("key")

      await runtime.enqueue(sampleEvent())
      await runtime.waitForFlushForTesting()

      XCTAssertEqual(calls, 1, "\(status): no immediate retry")
      let pending = await runtime.pendingBatchCount
      XCTAssertEqual(pending, 1, "\(status)")
      XCTAssertEqual(filesOnDisk().count, 1, "\(status): kept on disk")
      let retryScheduled = await runtime.hasScheduledRetry
      XCTAssertTrue(retryScheduled, "\(status)")

      StubURLProtocol.handler = { _ in (201, Self.accepted) }
      await runtime.waitForScheduledRetryForTesting()
      let stillPending = await runtime.pendingBatchCount
      XCTAssertEqual(stillPending, 0, "\(status): the later attempt sends it")
    }
  }

  /// Reports that arrive while an upload is stuck on a slow or sleeping
  /// server are saved straight away, not after it, so a kill meanwhile
  /// doesn't lose them. They're sent once the first upload finishes.
  func testReportsAreSavedWhileAnUploadIsStalled() async {
    let inFlight = expectation(description: "first upload in flight")
    let release = DispatchSemaphore(value: 0)
    var calls = 0
    StubURLProtocol.handler = { _ in
      calls += 1
      if calls == 1 {
        inFlight.fulfill()
        release.wait()
      }
      return (201, Self.accepted)
    }
    let runtime = runtime()
    await runtime.setAPIKeyForTesting("key")

    await runtime.enqueue(sampleEvent())
    await fulfillment(of: [inFlight], timeout: 5)
    await runtime.enqueue(sampleEvent())
    await runtime.enqueueMetrics([sampleMetric()])

    let pendingWhileStalled = await runtime.pendingBatchCount
    XCTAssertEqual(pendingWhileStalled, 3, "both later reports are in the outbox")
    XCTAssertEqual(filesOnDisk().count, 3, "and on disk")
    XCTAssertEqual(calls, 1, "the first upload is still in flight")

    release.signal()
    await runtime.waitForFlushForTesting()

    XCTAssertEqual(calls, 3, "the later reports go out after the first, once each")
    let pending = await runtime.pendingBatchCount
    XCTAssertEqual(pending, 0)
    XCTAssertTrue(filesOnDisk().isEmpty)
  }

  /// One NaN in a report must not make the whole batch fail to encode and
  /// be dropped.
  func testNonFiniteMetricValueStillSends() async {
    StubURLProtocol.handler = { _ in (201, Self.accepted) }
    let runtime = runtime()
    await runtime.setAPIKeyForTesting("key")
    let metric = MetricAggregateMapper.map(
      MetricAggregateSummary(
        states: [], windowStart: Date(), windowEnd: Date(),
        kind: .hitchTime(ratio: .nan, totalHitchMs: 12, totalAnimationMs: .infinity)))

    await runtime.enqueueMetrics([metric, sampleMetric()])
    await runtime.waitForFlushForTesting()

    let sent = Self.firstRequestBody()["metrics"] as? [[String: Any]]
    XCTAssertEqual(sent?.count, 2)
    XCTAssertNil(sent?.first?["hitchRatio"])
    XCTAssertEqual(sent?.first?["totalHitchMs"] as? Double, 12)
    let pending = await runtime.pendingBatchCount
    XCTAssertEqual(pending, 0)
    XCTAssertTrue(filesOnDisk().isEmpty)
  }
}
