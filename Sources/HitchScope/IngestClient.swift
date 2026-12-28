import Foundation

/// POSTs batches to hitchscope-backend's ingestion endpoints, with one
/// immediate retry on a retryable failure. Persistence and the slower
/// backoff retries live in `HitchScopeRuntime` and `Outbox`.
struct IngestClient: Sendable {
  private let baseURL: URL
  private let apiKey: String
  private let session: URLSession
  private let encoder: JSONEncoder

  init(baseURL: URL, apiKey: String, session: URLSession = .shared) {
    self.baseURL = baseURL
    self.apiKey = apiKey
    self.session = session
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    self.encoder = encoder
  }

  enum IngestError: Error {
    case invalidAPIKey
    case serverError(status: Int)
    case transportError(Error)
    case encodingFailed(Error)

    /// 5xx, 408, 429, timeouts and network errors are worth an immediate
    /// second try. Other statuses wait for `HitchScopeRuntime`'s backoff or
    /// are dropped (`shouldDrop`). 401 never retries — the key is wrong.
    var isRetryable: Bool {
      switch self {
      case .invalidAPIKey, .encodingFailed: false
      case .serverError(let status): status >= 500 || status == 408 || status == 429
      case .transportError: true
      }
    }

    /// Only when the server says the content itself is bad (400, 422), or
    /// the batch can't be encoded, would every later attempt fail the same
    /// way. Anything else, such as a 403 or 404 from a proxy or a suspended
    /// host, is kept for a later attempt (still bounded by the outbox's age
    /// and size limits). A 413 never gets here: `send` splits the request,
    /// and skips a single item that's still too large.
    var shouldDrop: Bool {
      switch self {
      case .encodingFailed: true
      case .serverError(let status): status == 400 || status == 422
      case .invalidAPIKey, .transportError: false
      }
    }
  }

  /// Result of `send`/`sendMetrics`: chunks POST strictly in order, so
  /// `sentCount` is always a safe prefix-length of the input array to drop
  /// from the caller's buffer — even when `error` is non-nil, since
  /// whichever chunks preceded the failing one were genuinely accepted by
  /// the server (or skipped, see `skippedCount`). Resending them on the next
  /// flush would duplicate-ingest them rather than "retry" anything.
  struct Outcome: Sendable {
    let sentCount: Int
    /// Items within `sentCount` that weren't sent: each alone got a 413.
    var skippedCount = 0
    /// Server-reported accepted count across whichever chunks succeeded —
    /// informational (logging) only, not what buffer-trimming should use:
    /// the server may accept fewer than a chunk's size for reasons that
    /// don't mean "resend the rest of this chunk" (e.g. validation).
    let accepted: Int
    let error: IngestError?
  }

  /// Sends an outbox batch to the endpoint for its kind.
  func send(_ batch: OutboxBatch) async -> Outcome {
    switch batch.payload {
    case .events(let events):
      await send(
        appVersion: batch.appVersion, osVersion: batch.osVersion,
        deviceModel: batch.deviceModel, events: events)
    case .metrics(let metrics):
      await sendMetrics(
        appVersion: batch.appVersion, osVersion: batch.osVersion,
        deviceModel: batch.deviceModel, metrics: metrics, sdkVersion: batch.sdkVersion)
    }
  }

  /// The backend's max batch size.
  static let maxItemsPerRequest = 500
  /// Under the server's 1 MiB body limit, with room to spare.
  static let maxBodyBytes = 900_000

  /// Sends one request per chunk of up to 500 events and about 900 KB.
  /// Returns once every chunk has either succeeded or exhausted its retry.
  func send(appVersion: String, osVersion: String, deviceModel: String, events: [IngestEvent]) async
    -> Outcome
  {
    await sendInChunks(events, path: "v1/ingest") {
      IngestRequest(
        appVersion: appVersion, osVersion: osVersion, deviceModel: deviceModel, events: $0)
    }
  }

  /// Same shape as `send`, for the separate metric-aggregates stream (a
  /// different endpoint, not a merged payload — matches the SDK's two
  /// independent `AsyncSequence`s and avoids coupling their batching cadence).
  func sendMetrics(
    appVersion: String, osVersion: String, deviceModel: String,
    metrics: [MetricAggregateIngestEvent], sdkVersion: String? = nil
  )
    async -> Outcome
  {
    await sendInChunks(metrics, path: "v1/ingest-metrics") {
      MetricAggregateIngestRequest(
        appVersion: appVersion, osVersion: osVersion, deviceModel: deviceModel, metrics: $0,
        sdkVersion: sdkVersion)
    }
  }

  private struct Progress {
    var sentCount = 0
    var skippedCount = 0
    var accepted = 0
  }

  private func sendInChunks<Item, Body: Encodable>(
    _ items: [Item], path: String, request: ([Item]) -> Body
  ) async -> Outcome {
    var progress = Progress()
    for chunk in items.chunked(into: Self.maxItemsPerRequest) {
      if let error = await sendSplitting(
        chunk[...], path: path, request: request, progress: &progress)
      {
        return Outcome(
          sentCount: progress.sentCount, skippedCount: progress.skippedCount,
          accepted: progress.accepted, error: error)
      }
    }
    return Outcome(
      sentCount: progress.sentCount, skippedCount: progress.skippedCount,
      accepted: progress.accepted, error: nil)
  }

  /// Sends `items` as one request, or in halves (in order) while its body is
  /// over `maxBodyBytes` or the server answers 413. A single item that still
  /// gets a 413 is skipped: no later attempt would fit it either. Returns
  /// the error that stopped it, with `progress` covering what went before.
  private func sendSplitting<Item, Body: Encodable>(
    _ items: ArraySlice<Item>, path: String, request: ([Item]) -> Body,
    progress: inout Progress
  ) async -> IngestError? {
    let body: Data
    do {
      body = try encoder.encode(request(Array(items)))
    } catch {
      return .encodingFailed(error)
    }
    if body.count > Self.maxBodyBytes, items.count > 1 {
      return await sendHalves(items, path: path, request: request, progress: &progress)
    }
    switch await postWithRetry(path: path, body: body) {
    case .success(let accepted):
      progress.sentCount += items.count
      progress.accepted += accepted
      return nil
    case .failure(.serverError(status: 413)) where items.count > 1:
      return await sendHalves(items, path: path, request: request, progress: &progress)
    case .failure(.serverError(status: 413)):
      progress.sentCount += 1
      progress.skippedCount += 1
      return nil
    case .failure(let error):
      return error
    }
  }

  private func sendHalves<Item, Body: Encodable>(
    _ items: ArraySlice<Item>, path: String, request: ([Item]) -> Body,
    progress: inout Progress
  ) async -> IngestError? {
    let middle = items.startIndex + items.count / 2
    if let error = await sendSplitting(
      items[..<middle], path: path, request: request, progress: &progress)
    {
      return error
    }
    return await sendSplitting(items[middle...], path: path, request: request, progress: &progress)
  }

  enum KeyCheckResult: Equatable, Sendable {
    case accepted(appName: String?)
    case rejected
    /// A network error: no answer from the server.
    case offline
    /// Any other status (a 5xx, a 429): the key's state is unknown.
    case unexpectedStatus(Int)
  }

  /// One `GET v1/ingest/check`, so a new install learns whether its key
  /// works without waiting for MetricKit's first report. Never retried:
  /// it's only feedback for the developer, and reporting doesn't depend on it.
  func checkKey() async -> KeyCheckResult {
    var urlRequest = URLRequest(url: baseURL.appendingPathComponent("v1/ingest/check"))
    urlRequest.httpMethod = "GET"
    urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
    urlRequest.timeoutInterval = 15

    do {
      let (data, response) = try await session.data(for: urlRequest)
      guard let httpResponse = response as? HTTPURLResponse else { return .offline }
      switch httpResponse.statusCode {
      case 200:
        let decoded = try? JSONDecoder().decode(KeyCheckResponse.self, from: data)
        return .accepted(appName: decoded?.appName)
      case 401:
        return .rejected
      default:
        return .unexpectedStatus(httpResponse.statusCode)
      }
    } catch {
      return .offline
    }
  }

  private func postWithRetry(path: String, body: Data) async -> Result<Int, IngestError> {
    let result = await attempt(path: path, body: body)
    if case .failure(let error) = result, error.isRetryable {
      return await attempt(path: path, body: body)
    }
    return result
  }

  private func attempt(path: String, body: Data) async -> Result<Int, IngestError> {
    var urlRequest = URLRequest(url: baseURL.appendingPathComponent(path))
    urlRequest.httpMethod = "POST"
    urlRequest.setValue("application/json", forHTTPHeaderField: "content-type")
    urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
    urlRequest.httpBody = body

    do {
      let (data, response) = try await session.data(for: urlRequest)
      guard let httpResponse = response as? HTTPURLResponse else {
        return .failure(.transportError(URLError(.badServerResponse)))
      }
      switch httpResponse.statusCode {
      case 201:
        let decoded = try JSONDecoder().decode(IngestResponse.self, from: data)
        return .success(decoded.accepted)
      case 401:
        return .failure(.invalidAPIKey)
      default:
        return .failure(.serverError(status: httpResponse.statusCode))
      }
    } catch {
      return .failure(.transportError(error))
    }
  }
}

extension Array {
  fileprivate func chunked(into size: Int) -> [[Element]] {
    guard size > 0, !isEmpty else { return isEmpty ? [] : [self] }
    return stride(from: 0, to: count, by: size).map {
      Array(self[$0..<Swift.min($0 + size, count)])
    }
  }
}
