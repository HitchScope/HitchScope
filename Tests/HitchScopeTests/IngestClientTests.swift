import XCTest

@testable import HitchScope

/// Stubs network responses so IngestClient can be tested without a real
/// network call. Each test installs a handler on `StubURLProtocol.handler`.
final class StubURLProtocol: URLProtocol {
  // Test-only stub state, deliberately not actor-isolated — each test sets
  // a fresh handler in setUp/the test body and runs serially, so there's
  // no real concurrent access despite Swift 6 not being able to prove that.
  nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
  nonisolated(unsafe) static var capturedRequests: [URLRequest] = []

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    StubURLProtocol.capturedRequests.append(request)
    guard let handler = StubURLProtocol.handler else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    let (status, body) = handler(request)
    let response = HTTPURLResponse(
      url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: body)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

final class IngestClientTests: XCTestCase {
  private func stubbedSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: config)
  }

  private func sampleEvent() -> IngestEvent {
    IngestEvent(type: .crash, states: [], occurredAt: Date(), payload: ["threadCount": .int(1)])
  }

  override func setUp() {
    super.setUp()
    StubURLProtocol.capturedRequests = []
    StubURLProtocol.handler = nil
  }

  func testSuccessfulSendReturnsAcceptedCount() async {
    StubURLProtocol.handler = { _ in (201, #"{"accepted": 1}"#.data(using: .utf8)!) }
    let client = IngestClient(
      baseURL: URL(string: "https://example.com")!, apiKey: "key", session: stubbedSession())

    let outcome = await client.send(
      appVersion: "1.0", osVersion: "27.0", deviceModel: "iPhone", events: [sampleEvent()])

    XCTAssertNil(outcome.error)
    XCTAssertEqual(outcome.accepted, 1)
    XCTAssertEqual(outcome.sentCount, 1)
    XCTAssertEqual(
      StubURLProtocol.capturedRequests.first?.value(forHTTPHeaderField: "x-api-key"), "key")
  }

  func test401DoesNotRetry() async {
    var callCount = 0
    StubURLProtocol.handler = { _ in
      callCount += 1
      return (401, Data())
    }
    let client = IngestClient(
      baseURL: URL(string: "https://example.com")!, apiKey: "bad-key", session: stubbedSession())

    let outcome = await client.send(
      appVersion: "1.0", osVersion: "27.0", deviceModel: "iPhone", events: [sampleEvent()])

    guard case .invalidAPIKey = outcome.error else {
      return XCTFail("expected invalidAPIKey failure")
    }
    XCTAssertEqual(outcome.sentCount, 0)
    XCTAssertEqual(callCount, 1, "401 should not be retried")
  }

  func testServerErrorRetriesOnceThenFails() async {
    var callCount = 0
    StubURLProtocol.handler = { _ in
      callCount += 1
      return (500, Data())
    }
    let client = IngestClient(
      baseURL: URL(string: "https://example.com")!, apiKey: "key", session: stubbedSession())

    let outcome = await client.send(
      appVersion: "1.0", osVersion: "27.0", deviceModel: "iPhone", events: [sampleEvent()])

    guard case .serverError(500) = outcome.error else {
      return XCTFail("expected serverError failure")
    }
    XCTAssertEqual(outcome.sentCount, 0)
    XCTAssertEqual(callCount, 2, "transient failure should be retried exactly once")
  }

  func testServerErrorSucceedsOnRetry() async {
    var callCount = 0
    StubURLProtocol.handler = { _ in
      callCount += 1
      return callCount == 1 ? (500, Data()) : (201, #"{"accepted": 1}"#.data(using: .utf8)!)
    }
    let client = IngestClient(
      baseURL: URL(string: "https://example.com")!, apiKey: "key", session: stubbedSession())

    let outcome = await client.send(
      appVersion: "1.0", osVersion: "27.0", deviceModel: "iPhone", events: [sampleEvent()])

    XCTAssertNil(outcome.error, "expected success on retry")
    XCTAssertEqual(outcome.accepted, 1)
    XCTAssertEqual(outcome.sentCount, 1)
    XCTAssertEqual(callCount, 2)
  }

  /// URLProtocol sees the body as a stream, not `httpBody`.
  private static func body(of request: URLRequest) -> Data {
    guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
      let read = stream.read(&buffer, maxLength: buffer.count)
      guard read > 0 else { break }
      data.append(buffer, count: read)
    }
    return data
  }

  private static func items(_ key: String, in request: URLRequest) -> [[String: Any]] {
    let json = try? JSONSerialization.jsonObject(with: body(of: request)) as? [String: Any]
    return json?[key] as? [[String: Any]] ?? []
  }

  /// A retry after a lost response resends the IDs the first try carried,
  /// so the server stores the items once.
  func testRetrySendsTheSameIds() async throws {
    var callCount = 0
    StubURLProtocol.handler = { _ in
      callCount += 1
      return callCount.isMultiple(of: 2)
        ? (201, #"{"accepted": 1}"#.data(using: .utf8)!) : (503, Data())
    }
    let client = IngestClient(
      baseURL: URL(string: "https://example.com")!, apiKey: "key", session: stubbedSession())
    var event = sampleEvent()
    event.eventId = UUID().uuidString
    let reportId = UUID().uuidString
    let metrics = (0..<2).map { index in
      var metric = MetricAggregateMapper.map(
        MetricAggregateSummary(
          states: [], windowStart: Date(), windowEnd: Date(), kind: .peakMemory(megabytes: 100)))
      metric.reportId = reportId
      metric.reportIndex = index
      return metric
    }

    let eventOutcome = await client.send(
      appVersion: "1.0", osVersion: "27.0", deviceModel: "iPhone", events: [event])
    let metricOutcome = await client.sendMetrics(
      appVersion: "1.0", osVersion: "27.0", deviceModel: "iPhone", metrics: metrics)

    XCTAssertNil(eventOutcome.error)
    XCTAssertNil(metricOutcome.error)
    let requests = StubURLProtocol.capturedRequests
    XCTAssertEqual(requests.count, 4, "each upload fails once, then its retry lands")

    for request in requests[0...1] {
      let events = Self.items("events", in: request)
      XCTAssertEqual(events.map { $0["eventId"] as? String }, [event.eventId])
    }
    for request in requests[2...3] {
      let sent = Self.items("metrics", in: request)
      XCTAssertEqual(sent.map { $0["reportId"] as? String }, [reportId, reportId])
      XCTAssertEqual(sent.map { $0["reportIndex"] as? Int }, [0, 1])
    }
  }

  func testRetryableStatuses() {
    for status in [500, 503, 408, 429] {
      XCTAssertTrue(IngestClient.IngestError.serverError(status: status).isRetryable, "\(status)")
    }
    for status in [400, 404, 413, 422] {
      XCTAssertFalse(IngestClient.IngestError.serverError(status: status).isRetryable, "\(status)")
    }
    XCTAssertFalse(IngestClient.IngestError.invalidAPIKey.isRetryable)
    XCTAssertTrue(IngestClient.IngestError.transportError(URLError(.timedOut)).isRetryable)
  }

  /// Only content the server calls bad is dropped; a 403 or 404 (a proxy,
  /// a suspended host) may work later.
  func testOnlyBadContentIsDropped() {
    for status in [400, 422] {
      XCTAssertTrue(IngestClient.IngestError.serverError(status: status).shouldDrop, "\(status)")
    }
    for status in [403, 404, 408, 429, 500, 503] {
      XCTAssertFalse(IngestClient.IngestError.serverError(status: status).shouldDrop, "\(status)")
    }
    XCTAssertFalse(IngestClient.IngestError.invalidAPIKey.shouldDrop)
    XCTAssertFalse(IngestClient.IngestError.transportError(URLError(.timedOut)).shouldDrop)
    XCTAssertTrue(IngestClient.IngestError.encodingFailed(URLError(.unknown)).shouldDrop)
  }

  private func largeEvent(bytes: Int) -> IngestEvent {
    IngestEvent(
      type: .hang, states: [], occurredAt: Date(),
      payload: ["padding": .string(String(repeating: "x", count: bytes))])
  }

  func testLargeBatchIsSplitUnderTheSizeLimit() async {
    StubURLProtocol.handler = { request in
      let count = Self.items("events", in: request).count
      return (201, #"{"accepted": \#(count)}"#.data(using: .utf8)!)
    }
    let client = IngestClient(
      baseURL: URL(string: "https://example.com")!, apiKey: "key", session: stubbedSession())
    let events = (0..<10).map { _ in largeEvent(bytes: 200_000) }

    let outcome = await client.send(
      appVersion: "1.0", osVersion: "27.0", deviceModel: "iPhone", events: events)

    XCTAssertNil(outcome.error)
    XCTAssertEqual(outcome.sentCount, 10)
    XCTAssertEqual(outcome.accepted, 10)
    let requests = StubURLProtocol.capturedRequests
    XCTAssertGreaterThan(requests.count, 1)
    for request in requests {
      XCTAssertLessThanOrEqual(Self.body(of: request).count, IngestClient.maxBodyBytes)
    }
    XCTAssertEqual(requests.map { Self.items("events", in: $0).count }.reduce(0, +), 10)
  }

  func test413SplitsTheRequest() async {
    StubURLProtocol.handler = { request in
      let count = Self.items("events", in: request).count
      return count > 1 ? (413, Data()) : (201, #"{"accepted": 1}"#.data(using: .utf8)!)
    }
    let client = IngestClient(
      baseURL: URL(string: "https://example.com")!, apiKey: "key", session: stubbedSession())
    var events = (0..<4).map { _ in sampleEvent() }
    for index in events.indices { events[index].eventId = "event-\(index)" }

    let outcome = await client.send(
      appVersion: "1.0", osVersion: "27.0", deviceModel: "iPhone", events: events)

    XCTAssertNil(outcome.error)
    XCTAssertEqual(outcome.sentCount, 4)
    XCTAssertEqual(outcome.skippedCount, 0)
    let accepted = StubURLProtocol.capturedRequests
      .map { Self.items("events", in: $0) }
      .filter { $0.count == 1 }
      .map { $0[0]["eventId"] as? String }
    XCTAssertEqual(accepted, ["event-0", "event-1", "event-2", "event-3"], "sent in order")
  }

  /// One item the server won't take at any size is skipped, not allowed to
  /// block the items after it.
  func testSingleItemThatGets413IsSkipped() async {
    StubURLProtocol.handler = { request in
      let events = Self.items("events", in: request)
      let tooLarge = events.contains { $0["eventId"] as? String == "huge" }
      return tooLarge
        ? (413, Data()) : (201, #"{"accepted": \#(events.count)}"#.data(using: .utf8)!)
    }
    let client = IngestClient(
      baseURL: URL(string: "https://example.com")!, apiKey: "key", session: stubbedSession())
    var events = (0..<3).map { _ in sampleEvent() }
    events[1].eventId = "huge"

    let outcome = await client.send(
      appVersion: "1.0", osVersion: "27.0", deviceModel: "iPhone", events: events)

    XCTAssertNil(outcome.error)
    XCTAssertEqual(outcome.sentCount, 3)
    XCTAssertEqual(outcome.skippedCount, 1)
    XCTAssertEqual(outcome.accepted, 2)
  }

  func testClientErrorDoesNotRetry() async {
    var callCount = 0
    StubURLProtocol.handler = { _ in
      callCount += 1
      return (422, Data())
    }
    let client = IngestClient(
      baseURL: URL(string: "https://example.com")!, apiKey: "key", session: stubbedSession())

    let outcome = await client.send(
      appVersion: "1.0", osVersion: "27.0", deviceModel: "iPhone", events: [sampleEvent()])

    guard case .serverError(422) = outcome.error else {
      return XCTFail("expected serverError(422)")
    }
    XCTAssertEqual(callCount, 1, "a 4xx other than 408/429 should not be retried")
  }

  /// Regression test for a duplicate-ingestion risk: if a batch spans more
  /// than one 500-event chunk and an earlier chunk succeeds before a later
  /// one fails, `sentCount` must reflect only the chunk(s) that actually
  /// reached the server - not 0 (which would make the caller resend an
  /// already-ingested chunk on retry) and not the full input count (which
  /// would make the caller drop events that were never sent).
  func testPartialChunkFailureReportsOnlySentPrefix() async {
    var callCount = 0
    StubURLProtocol.handler = { request in
      callCount += 1
      // First chunk (request 1, retried once on failure would be requests
      // 1-2) succeeds; the second chunk (request 3) fails and exhausts its
      // own retry (request 4).
      return callCount <= 1 ? (201, #"{"accepted": 500}"#.data(using: .utf8)!) : (500, Data())
    }
    let client = IngestClient(
      baseURL: URL(string: "https://example.com")!, apiKey: "key", session: stubbedSession())
    let events = (0..<600).map { _ in sampleEvent() }

    let outcome = await client.send(
      appVersion: "1.0", osVersion: "27.0", deviceModel: "iPhone", events: events)

    guard case .serverError(500) = outcome.error else {
      return XCTFail("expected the second chunk's serverError to propagate")
    }
    XCTAssertEqual(
      outcome.sentCount, 500, "only the first (successful) chunk should count as sent")
  }
}
