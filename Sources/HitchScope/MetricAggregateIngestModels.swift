import Foundation

/// One metric aggregate as sent over the wire to `POST /v1/ingest-metrics`.
/// `kind` is MetricKit's own case name ("hangTime", "cpuTime", ...) - a
/// plain string, not a shared enum with the backend, so new MetricKit cases
/// in a future OS need no SDK/backend coordination. Only the "hero" kinds
/// (hangTime/hitchTime/extendedLaunch/peakMemory) populate the summary
/// fields; everything else leaves them nil and relies on `raw`.
struct MetricAggregateIngestEvent: Codable, Sendable {
  let kind: String
  let states: [StateEntry]
  let windowStart: Date
  let windowEnd: Date
  let sampleCount: Int?
  let p50Ms: Double?
  let p95Ms: Double?
  let meanMs: Double?
  let hitchRatio: Double?
  let totalHitchMs: Double?
  let totalAnimMs: Double?
  let peakMemoryMB: Double?
  /// `MetricAggregateSource.rawValue` - which part of the `MetricReport` this
  /// was built from ("stateSnapshot" or "fullDayInterval"). Kept as a plain
  /// string, matching `kind`'s own "no shared enum with the backend" choice.
  let source: String
  let raw: [String: JSONValue]
  /// The app, OS and device from the report's own environment - see
  /// `IngestEvent`'s fields of the same names.
  var appVersion: String? = nil
  var osVersion: String? = nil
  var deviceModel: String? = nil
  /// One UUID per `MetricReport`, shared by every item built from it, with
  /// `reportIndex` its place in that report (0...n-1). Made once when the
  /// report arrives and kept in the outbox, so a retry resends the same pair
  /// and the server counts devices by report and stores each item once.
  /// Omitted by metrics saved before IDs existed.
  var reportId: String? = nil
  var reportIndex: Int? = nil
}

/// The top-level `appVersion`/`osVersion`/`deviceModel` are the fallback for
/// metrics that don't carry their own (see `MetricAggregateIngestEvent`).
struct MetricAggregateIngestRequest: Codable, Sendable {
  let appVersion: String
  let osVersion: String
  let deviceModel: String
  let metrics: [MetricAggregateIngestEvent]
  /// `HitchScope.version` of the SDK that saved the batch. Omitted for
  /// batches saved by an SDK older than the field.
  var sdkVersion: String? = nil
}
