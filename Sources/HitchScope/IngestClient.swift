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

    /// 5xx, 408, 429, timeouts and network errors are worth another try;
    /// other 4xx (and a batch that can't be encoded) would fail the same way
    /// again. 401 never retries — the key is wrong.
    var isRetryable: Bool {
      switch self {
      case .invalidAPIKey, .encodingFailed: false
      case .serverError(let status): status >= 500 || status == 408 || status == 429
      case .transportError: true
      }
    }
  }

  /// Result of `send`/`sendMetrics`: chunks POST strictly in order, so
  /// `sentCount` is always a safe prefix-length of the input array to drop
  /// from the caller's buffer — even when `error` is non-nil, since
  /// whichever chunks preceded the failing one were genuinely accepted by
  /// the server. Resending them on the next flush would duplicate-ingest
  /// them rather than "retry" anything.
  struct Outcome: Sendable {
    let sentCount: Int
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

  /// Sends one request per chunk of up to 500 events (the backend's max
  /// batch size). Returns once every chunk has either succeeded or
  /// exhausted its retry.
  func send(appVersion: String, osVersion: String, deviceModel: String, events: [IngestEvent]) async
    -> Outcome
  {
    var sentCount = 0
    var totalAccepted = 0
    for chunk in events.chunked(into: 500) {
      let request = IngestRequest(
        appVersion: appVersion, osVersion: osVersion, deviceModel: deviceModel, events: chunk)
      switch await postWithRetry(path: "v1/ingest", body: request) {
      case .success(let accepted):
        sentCount += chunk.count
        totalAccepted += accepted
      case .failure(let error):
        return Outcome(sentCount: sentCount, accepted: totalAccepted, error: error)
      }
    }
    return Outcome(sentCount: sentCount, accepted: totalAccepted, error: nil)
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
    var sentCount = 0
    var totalAccepted = 0
    for chunk in metrics.chunked(into: 500) {
      let request = MetricAggregateIngestRequest(
        appVersion: appVersion, osVersion: osVersion, deviceModel: deviceModel, metrics: chunk,
        sdkVersion: sdkVersion)
      switch await postWithRetry(path: "v1/ingest-metrics", body: request) {
      case .success(let accepted):
        sentCount += chunk.count
        totalAccepted += accepted
      case .failure(let error):
        return Outcome(sentCount: sentCount, accepted: totalAccepted, error: error)
      }
    }
    return Outcome(sentCount: sentCount, accepted: totalAccepted, error: nil)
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

  private func postWithRetry<Body: Encodable>(path: String, body: Body) async -> Result<
    Int, IngestError
  > {
    let result = await attempt(path: path, body: body)
    if case .failure(let error) = result, error.isRetryable {
      return await attempt(path: path, body: body)
    }
    return result
  }

  private func attempt<Body: Encodable>(path: String, body: Body) async -> Result<Int, IngestError>
  {
    var urlRequest = URLRequest(url: baseURL.appendingPathComponent(path))
    urlRequest.httpMethod = "POST"
    urlRequest.setValue("application/json", forHTTPHeaderField: "content-type")
    urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")

    do {
      urlRequest.httpBody = try encoder.encode(body)
    } catch {
      return .failure(.encodingFailed(error))
    }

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
