import CryptoKit
import Foundation
import os.log

#if canImport(UIKit)
  import UIKit
#endif

actor HitchScopeRuntime {
  static let shared = HitchScopeRuntime()

  private static let log = OSLog(subsystem: "com.hitchscope.sdk", category: "HitchScope")
  private static let defaultBaseURL = URL(string: "https://api.hitchscope.com")!
  /// After `IngestClient`'s immediate retry fails: about 30 s, 2 min and
  /// 10 min while the app is running, then wait for the next launch or
  /// foreground. Free-tier hosts that sleep when idle take ~30 s to wake.
  static let defaultRetryDelays: [Duration] = [.seconds(30), .seconds(120), .seconds(600)]
  /// The launch key check runs at most this often, so frequent launches
  /// don't add traffic.
  static let keyCheckInterval: TimeInterval = 24 * 60 * 60
  private static let keyCheckDateDefaultsKey = "com.hitchscope.sdk.keyCheck.date"
  private static let keyCheckKeyDefaultsKey = "com.hitchscope.sdk.keyCheck.keyFingerprint"

  private let baseURL: URL
  private let session: URLSession
  private let retryDelays: [Duration]
  private let outbox: Outbox
  private let defaults: UserDefaults
  private let now: @Sendable () -> Date
  private var apiKey: String?
  private var declaredDomains: Set<String> = []
  // Type-erased: MetricKitBridge is iOS 27+ only, but this actor itself
  // must stay available at the package's lower floor so the public API
  // (HitchScope.configure/reportState/updateVolatileMetadata) is callable
  // unconditionally from any app code - it simply never gets constructed,
  // and every use of it below is behind its own `#available` check, on
  // earlier OS versions.
  private var bridge: Any?
  private var foregroundObserver: (any NSObjectProtocol)?

  /// The flush in progress, if any. Only one runs at a time, so a batch is
  /// never in flight twice; a flush requested meanwhile sets
  /// `needsAnotherPass` and waits for this one, which picks up the new batch.
  private var flushTask: Task<Void, Never>?
  private var needsAnotherPass = false
  private var retryTask: Task<Void, Never>?
  /// Index into `retryDelays` of the next backoff retry. Reset by a flush
  /// that empties the outbox, and on foreground.
  private var retryAttempt = 0

  /// The last key check's console message: a test-only seam, like
  /// `lastRejectionReason`.
  private(set) var lastKeyCheckMessage: String?

  /// Set right before a guard's early return in `reportState`/
  /// `updateVolatileMetadata` — a lightweight, test-only observability
  /// seam so guard behavior is assertable without mocking `MetricKitBridge`
  /// (which would require abstracting it behind a protocol purely for
  /// testing, more machinery than this warrants). `nil` after a call that
  /// passed both guards.
  private(set) var lastRejectionReason: String?

  /// Test-only: once `recordAppliedStatesForTesting()` turns it on, each
  /// `reportState` that passes the guards is added as "domain=label" ("nil"
  /// for a cleared state), so tests can check the order calls were applied
  /// in. `nil`, and never grows, outside tests.
  private(set) var appliedStateLog: [String]?

  // Not private: tests construct fresh instances directly rather than
  // sharing `.shared`'s process-lifetime state (start() is intentionally
  // idempotent, which would otherwise make guard behavior untestable
  // across multiple test methods in the same process). Tests also pass their
  // own outbox directory, stubbed session and short retry delays.
  init(
    outboxDirectory: URL? = Outbox.defaultDirectory(), baseURL: URL? = nil,
    session: URLSession = .shared, retryDelays: [Duration] = defaultRetryDelays,
    defaults: UserDefaults = .standard, now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.outbox = Outbox(directory: outboxDirectory)
    self.baseURL = baseURL ?? Self.defaultBaseURL
    self.session = session
    self.retryDelays = retryDelays
    self.defaults = defaults
    self.now = now
  }

  /// Test-only seam: exercises the guard logic in `reportState`/
  /// `updateVolatileMetadata` without constructing a real `MetricKitBridge`
  /// (which requires a live `MetricManager`).
  func setDeclaredDomainsForTesting(_ domains: Set<String>) {
    declaredDomains = Set(domains.map { Self.truncatedStateName($0, kind: "domain") })
  }

  /// Test-only seam: sets the key `start` would, without starting MetricKit.
  func setAPIKeyForTesting(_ apiKey: String) {
    self.apiKey = apiKey
  }

  func recordAppliedStatesForTesting() {
    appliedStateLog = []
  }

  var pendingBatchCount: Int { outbox.entries.count }
  var hasScheduledRetry: Bool { retryTask != nil }

  /// Test-only: waits for the scheduled backoff retry (and its flush) to finish.
  func waitForScheduledRetryForTesting() async {
    await retryTask?.value
  }

  func start(apiKey: String, trackedStates: Set<String>) {
    guard self.apiKey == nil else { return }  // idempotent: ignore a second configure()
    self.apiKey = apiKey
    // Truncated like `reportState`'s domains, so they still match.
    let trackedStates = Set(trackedStates.map { Self.truncatedStateName($0, kind: "domain") })
    self.declaredDomains = trackedStates

    // .default, not .info - .info is only kept in a volatile memory buffer
    // and routinely evicted before anyone looks, especially outside a live
    // Xcode session; .default is what actually persists to disk.
    os_log(
      .default, log: Self.log, "configured with domains: %{public}@",
      trackedStates.sorted().joined(separator: ", "))

    guard #available(iOS 27, *) else {
      os_log(
        .default, log: Self.log,
        "running as a no-op on this OS version - HitchScope requires iOS 27+")
      return
    }
    let bridge = MetricKitBridge(domains: trackedStates, sink: self)
    self.bridge = bridge
    Task { await bridge.start() }

    // Confirm the key now instead of at the first flush, which can be a day
    // away. In the background: configure() and reporting never wait on it.
    Task { _ = await checkAPIKeyIfDue() }

    // Send whatever an earlier launch left unsent, and again each time the
    // app comes back to the foreground.
    Task { await flush() }
    #if canImport(UIKit)
      foregroundObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil
      ) { [weak self] _ in
        Task { await self?.appDidBecomeActive() }
      }
    #endif
  }

  /// Checks the key with the backend and logs the result, unless this key
  /// was already checked in the last 24 hours. Returns `nil` when skipped.
  /// Only an answer from the server counts as a check: offline, the next
  /// launch tries again. Never logs the key itself.
  func checkAPIKeyIfDue() async -> IngestClient.KeyCheckResult? {
    guard let apiKey else { return nil }
    // A fingerprint, not the key, so a changed key is checked straight away.
    let fingerprint = SHA256.hash(data: Data(apiKey.utf8))
      .map { String(format: "%02x", $0) }.joined()
    if defaults.string(forKey: Self.keyCheckKeyDefaultsKey) == fingerprint,
      let last = defaults.object(forKey: Self.keyCheckDateDefaultsKey) as? Date,
      now().timeIntervalSince(last) < Self.keyCheckInterval
    {
      return nil
    }

    let client = IngestClient(baseURL: baseURL, apiKey: apiKey, session: session)
    let result = await client.checkKey()
    switch result {
    case .accepted(let appName):
      let message = appName.map { "API key accepted for \($0)" } ?? "API key accepted"
      lastKeyCheckMessage = message
      os_log(.default, log: Self.log, "%{public}@", message)
    case .rejected:
      let message = "API key rejected (401): check the key in Settings → Apps"
      lastKeyCheckMessage = message
      os_log(.error, log: Self.log, "%{public}@", message)
    case .offline:
      lastKeyCheckMessage = "key check skipped (offline)"
      os_log(.info, log: Self.log, "key check skipped (offline)")
      return result
    case .unexpectedStatus(let status):
      lastKeyCheckMessage = "key check skipped (status \(status))"
      os_log(.info, log: Self.log, "key check skipped (status %d)", status)
      return result
    }
    defaults.set(now(), forKey: Self.keyCheckDateDefaultsKey)
    defaults.set(fingerprint, forKey: Self.keyCheckKeyDefaultsKey)
    return result
  }

  /// A fresh chance after the backoff ran out (or while it's waiting):
  /// coming to the foreground often means the network's back too.
  func appDidBecomeActive() async {
    retryTask?.cancel()
    retryTask = nil
    retryAttempt = 0
    await flush()
  }

  /// The server's limit on a state's domain and label, in characters
  /// (UTF-16 code units, as the server counts them).
  static let maxStateNameLength = 256

  /// `name` cut to `maxStateNameLength` on a character boundary, logged when
  /// it's cut: the server rejects a whole metric batch with a longer one.
  static func truncatedStateName(_ name: String, kind: String) -> String {
    guard name.utf16.count > maxStateNameLength else { return name }
    var truncated = ""
    var length = 0
    for character in name {
      length += character.utf16.count
      guard length <= maxStateNameLength else { break }
      truncated.append(character)
    }
    os_log(
      .error, log: log, "state %{public}@ longer than %d characters was truncated: %{public}@",
      kind, maxStateNameLength, truncated)
    return truncated
  }

  func reportState(
    domain: String, label: String?, stableMetadata: [String: HitchScopeMetadataValue],
    volatileMetadata: [String: HitchScopeMetadataValue]
  ) async {
    let domain = Self.truncatedStateName(domain, kind: "domain")
    let label = label.map { Self.truncatedStateName($0, kind: "label") }
    guard declaredDomains.contains(domain) else {
      lastRejectionReason = "undeclaredDomain"
      os_log(
        .error, log: Self.log,
        "reportState(%{public}@, ...) ignored: domain was not declared in configure(trackedStates:)",
        domain)
      return
    }
    // Apple's API treats nil as "clear the active state" but crashes the
    // process on an empty string — refuse rather than forward it.
    if let label, label.isEmpty {
      lastRejectionReason = "emptyLabel"
      os_log(
        .error, log: Self.log,
        "reportState(%{public}@, label: \"\") ignored: pass nil to clear a state, not an empty string",
        domain)
      return
    }
    lastRejectionReason = nil
    appliedStateLog?.append("\(domain)=\(label ?? "nil")")
    guard #available(iOS 27, *), let bridge = bridge as? MetricKitBridge else { return }
    await bridge.reportState(
      domain: domain, label: label, stableMetadata: stableMetadata,
      volatileMetadata: volatileMetadata)
  }

  func updateVolatileMetadata(domain: String, metadata: [String: HitchScopeMetadataValue]) async {
    let domain = Self.truncatedStateName(domain, kind: "domain")
    guard declaredDomains.contains(domain) else {
      lastRejectionReason = "undeclaredDomain"
      os_log(
        .error, log: Self.log,
        "updateVolatileMetadata(%{public}@, ...) ignored: domain was not declared in configure(trackedStates:)",
        domain)
      return
    }
    lastRejectionReason = nil
    guard #available(iOS 27, *), let bridge = bridge as? MetricKitBridge else { return }
    await bridge.updateVolatileMetadata(domain: domain, metadata: metadata)
  }

  /// Returns once the event is saved in the outbox. The upload starts in
  /// the background, so a slow or sleeping server doesn't hold up the next
  /// report: it's saved straight away too, not after the upload finishes.
  func enqueue(_ event: IngestEvent) {
    outbox.add(Self.batch(.events([event])))
    startFlush()
  }

  /// Metric aggregates arrive as a whole `MetricReport` at once (roughly
  /// daily), already batched by the caller — saved and flushed together
  /// as one batch rather than one per value. Like `enqueue`, returns once
  /// it's saved, without waiting for the upload.
  func enqueueMetrics(_ events: [MetricAggregateIngestEvent]) {
    guard !events.isEmpty else { return }
    outbox.add(Self.batch(.metrics(events)))
    startFlush()
  }

  /// The batch-level app/OS/device is only the fallback: each event and
  /// metric carries the values from its own MetricKit report when it has them.
  private static func batch(_ payload: OutboxBatch.Payload) -> OutboxBatch {
    OutboxBatch(
      createdAt: Date(), appVersion: DeviceMetadata.appVersion,
      osVersion: DeviceMetadata.osVersion, deviceModel: DeviceMetadata.deviceModel,
      payload: payload, sdkVersion: HitchScope.version)
  }

  /// Sends everything in the outbox, oldest first. Returns once this flush,
  /// or the one already in progress, has finished.
  func flush() async {
    startFlush()
    await flushTask?.value
  }

  /// Starts a flush without waiting for it. If one is already in progress,
  /// it makes another pass for whatever was added meanwhile.
  private func startFlush() {
    if flushTask != nil {
      needsAnotherPass = true
      return
    }
    flushTask = Task { await drain() }
  }

  /// Test-only: waits for the flush in progress, if any, to finish.
  func waitForFlushForTesting() async {
    await flushTask?.value
  }

  private enum DrainResult {
    case done
    case retryLater
    case invalidAPIKey
  }

  private func drain() async {
    var result: DrainResult
    repeat {
      needsAnotherPass = false
      result = await drainOnce()
    } while needsAnotherPass && result == .done
    // Cleared in the same actor turn as the last `needsAnotherPass` check,
    // so a flush requested after this point starts a new pass.
    flushTask = nil

    switch result {
    case .done:
      retryTask?.cancel()
      retryTask = nil
      retryAttempt = 0
    case .retryLater:
      scheduleRetry()
    case .invalidAPIKey:
      // Kept on disk for a later launch (perhaps with a corrected key), but
      // not retried in this one: the same key would fail the same way.
      break
    }
  }

  private func drainOnce() async -> DrainResult {
    guard let apiKey else { return .done }
    let client = IngestClient(baseURL: baseURL, apiKey: apiKey, session: session)
    for entry in outbox.entries {
      let outcome = await client.send(entry.batch)
      // Drop whatever was actually sent, even on a partial failure (some
      // chunks succeeded before one failed): resending them would ingest
      // them twice.
      outbox.markSent(outcome.sentCount, of: entry.id)
      if outcome.skippedCount > 0 {
        os_log(
          .error, log: Self.log, "dropped %d item(s) too large for the server (413)",
          outcome.skippedCount)
      }
      guard let error = outcome.error else {
        os_log(.default, log: Self.log, "flushed %d item(s)", outcome.accepted)
        continue
      }
      if case .invalidAPIKey = error {
        os_log(.error, log: Self.log, "flush failed: the API key was rejected (401)")
        return .invalidAPIKey
      }
      if error.shouldDrop {
        // The server says the content is bad (400, 422), or the batch can't
        // be encoded: a retry can't fix it, so drop it so it doesn't block
        // the rest.
        os_log(
          .error, log: Self.log, "dropping a batch the server can't accept: %{public}@",
          String(describing: error))
        outbox.remove(entry.id)
        continue
      }
      // Anything else (5xx, timeouts, offline, or a 403/404 from a proxy or
      // a suspended host) may work later: keep it, within the outbox's limits.
      os_log(
        .error, log: Self.log, "flush failed, will retry: %{public}@",
        String(describing: error))
      return .retryLater
    }
    return .done
  }

  private func scheduleRetry() {
    guard retryTask == nil, retryAttempt < retryDelays.count else { return }
    let delay = retryDelays[retryAttempt]
    retryAttempt += 1
    retryTask = Task {
      try? await Task.sleep(for: delay)
      await retryFired()
    }
  }

  private func retryFired() async {
    // Checked on the actor, where cancellation happens, so a retry replaced
    // by `appDidBecomeActive` can't clear its replacement.
    guard !Task.isCancelled else { return }
    retryTask = nil
    await flush()
  }
}
