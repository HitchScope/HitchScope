import Foundation

/// Pure mapping from a `MetricAggregateSummary` to the wire-format
/// `MetricAggregateIngestEvent`. Plain types only — no Apple framework
/// types, no availability annotation, fully unit-testable.
enum MetricAggregateMapper {
  /// `isDevelopmentBuild` adds `raw.isDevelopmentBuild: true` (see
  /// `BuildEnvironment.shouldFlagReport`); otherwise the key is left out.
  static func map(
    _ summary: MetricAggregateSummary, isDevelopmentBuild: Bool = false
  ) -> MetricAggregateIngestEvent {
    var event = mapSummary(summary)
    if isDevelopmentBuild { event.raw["isDevelopmentBuild"] = .bool(true) }
    return event
  }

  private static func mapSummary(_ summary: MetricAggregateSummary) -> MetricAggregateIngestEvent {
    switch summary.kind {
    case .hangTime(let buckets):
      let stats = percentileStats(buckets: buckets)
      return event(
        summary, kind: "hangTime",
        sampleCount: stats.sampleCount, p50Ms: stats.p50Ms, p95Ms: stats.p95Ms,
        meanMs: stats.meanMs,
        raw: rawFromBuckets(buckets)
      )

    case .hitchTime(let ratio, let totalHitchMs, let totalAnimationMs):
      return event(
        summary, kind: "hitchTime",
        hitchRatio: ratio, totalHitchMs: totalHitchMs, totalAnimMs: totalAnimationMs,
        raw: [
          "ratio": .double(ratio),
          "totalHitchTime": .double(totalHitchMs),
          "totalAnimationTime": .double(totalAnimationMs),
        ]
      )

    case .extendedLaunch(let buckets):
      let stats = percentileStats(buckets: buckets)
      return event(
        summary, kind: "extendedLaunch",
        sampleCount: stats.sampleCount, p50Ms: stats.p50Ms, p95Ms: stats.p95Ms,
        meanMs: stats.meanMs,
        raw: rawFromBuckets(buckets)
      )

    case .peakMemory(let megabytes):
      return event(
        summary, kind: "peakMemory",
        peakMemoryMB: megabytes,
        raw: ["valueMB": .double(megabytes)]
      )

    case .cpuTime(let ms):
      return event(summary, kind: "cpuTime", raw: ["valueMs": .double(ms)])

    case .cpuInstructionsCount(let count):
      return event(summary, kind: "cpuInstructionsCount", raw: ["value": .int(count)])

    case .gpuTime(let ms):
      return event(summary, kind: "gpuTime", raw: ["valueMs": .double(ms)])

    case .totalWiFiUpload(let bytes):
      return event(summary, kind: "totalWiFiUpload", raw: ["valueBytes": .double(bytes)])

    case .totalWiFiDownload(let bytes):
      return event(summary, kind: "totalWiFiDownload", raw: ["valueBytes": .double(bytes)])

    case .totalCellularUpload(let bytes):
      return event(summary, kind: "totalCellularUpload", raw: ["valueBytes": .double(bytes)])

    case .totalCellularDownload(let bytes):
      return event(summary, kind: "totalCellularDownload", raw: ["valueBytes": .double(bytes)])

    case .foregroundTermination(let termination):
      return event(
        summary, kind: "foregroundTermination", raw: terminationRaw(termination))

    case .backgroundTermination(let termination):
      return event(
        summary, kind: "backgroundTermination", raw: terminationRaw(termination))

    case .generic(let kindName, let encodedValue):
      let raw = (try? JSONDecoder().decode([String: JSONValue].self, from: encodedValue)) ?? [:]
      return event(summary, kind: kindName, raw: raw)
    }
  }

  private static func terminationRaw(_ termination: TerminationSummary) -> [String: JSONValue] {
    var raw: [String: JSONValue] = [
      "normalCount": .int(termination.normalCount),
      "memoryLimitCount": .int(termination.memoryLimitCount),
      "badAccessCount": .int(termination.badAccessCount),
      "abnormalCount": .int(termination.abnormalCount),
      "illegalInstructionCount": .int(termination.illegalInstructionCount),
      "watchdogCount": .int(termination.watchdogCount),
    ]
    if let highCPUCount = termination.highCPUCount { raw["highCPUCount"] = .int(highCPUCount) }
    if let systemPressureCount = termination.systemPressureCount {
      raw["systemPressureCount"] = .int(systemPressureCount)
    }
    if let fileLockCount = termination.fileLockCount { raw["fileLockCount"] = .int(fileLockCount) }
    if let taskTimeoutCount = termination.taskTimeoutCount {
      raw["taskTimeoutCount"] = .int(taskTimeoutCount)
    }
    return raw
  }

  // MARK: - Histogram -> percentile stats

  struct PercentileStats {
    let sampleCount: Int
    let p50Ms: Double?
    let p95Ms: Double?
    let meanMs: Double?
  }

  /// Estimates sample count, p50, p95, and mean from histogram buckets.
  /// Percentiles are estimated as the midpoint of the bucket containing the
  /// target cumulative-count rank — a simple, defensible approximation given
  /// only bucketed data, not exact sample-level percentiles.
  static func percentileStats(buckets: [BucketSummary]) -> PercentileStats {
    let totalCount = buckets.reduce(0) { $0 + $1.count }
    guard totalCount > 0 else {
      return PercentileStats(sampleCount: 0, p50Ms: nil, p95Ms: nil, meanMs: nil)
    }

    let sorted = buckets.sorted { $0.lowerBoundMs < $1.lowerBoundMs }

    func percentile(_ p: Double) -> Double {
      let targetRank = p * Double(totalCount)
      var cumulative = 0
      for bucket in sorted {
        cumulative += bucket.count
        if Double(cumulative) >= targetRank {
          return (bucket.lowerBoundMs + bucket.upperBoundMs) / 2
        }
      }
      let last = sorted[sorted.count - 1]
      return (last.lowerBoundMs + last.upperBoundMs) / 2
    }

    let weightedSum = sorted.reduce(0.0) { sum, bucket in
      sum + (bucket.lowerBoundMs + bucket.upperBoundMs) / 2 * Double(bucket.count)
    }

    return PercentileStats(
      sampleCount: totalCount,
      p50Ms: percentile(0.5),
      p95Ms: percentile(0.95),
      meanMs: weightedSum / Double(totalCount)
    )
  }

  private static func rawFromBuckets(_ buckets: [BucketSummary]) -> [String: JSONValue] {
    [
      "buckets": .array(
        buckets.map {
          .object([
            "lowerBoundMs": .double($0.lowerBoundMs),
            "upperBoundMs": .double($0.upperBoundMs),
            "count": .int($0.count),
          ])
        })
    ]
  }

  private static func finite(_ value: Double?) -> Double? {
    value.flatMap { $0.isFinite ? $0 : nil }
  }

  /// `raw` minus any non-finite double, at any depth.
  private static func withoutNonFinite(_ raw: [String: JSONValue]) -> [String: JSONValue] {
    raw.compactMapValues(finiteOnly)
  }

  private static func finiteOnly(_ value: JSONValue) -> JSONValue? {
    switch value {
    case .double(let number): number.isFinite ? value : nil
    case .array(let items): .array(items.compactMap(finiteOnly))
    case .object(let fields): .object(withoutNonFinite(fields))
    case .string, .int, .bool, .null: value
    }
  }

  private static func event(
    _ summary: MetricAggregateSummary,
    kind: String,
    sampleCount: Int? = nil,
    p50Ms: Double? = nil,
    p95Ms: Double? = nil,
    meanMs: Double? = nil,
    hitchRatio: Double? = nil,
    totalHitchMs: Double? = nil,
    totalAnimMs: Double? = nil,
    peakMemoryMB: Double? = nil,
    raw: [String: JSONValue]
  ) -> MetricAggregateIngestEvent {
    // Report-level context, not specific to any one metric kind - same
    // three keys on every event, regardless of kind.
    var raw = raw
    raw["lowPowerModeEnabled"] = .bool(summary.lowPowerModeEnabled)
    raw["isTestFlightApp"] = .bool(summary.isTestFlightApp)
    raw["hasExceededStateLimit"] = .bool(summary.hasExceededStateLimit)
    if let osBuildNumber = summary.osBuildNumber { raw["osBuildNumber"] = .string(osBuildNumber) }
    // Only when true: most reports cover a single app version.
    if summary.includesMultipleApplicationVersions {
      raw["includesMultipleApplicationVersions"] = .bool(true)
    }

    // JSON has no NaN or infinity: one would make the whole batch fail to
    // encode, so it's left out instead.
    return MetricAggregateIngestEvent(
      kind: kind,
      states: summary.states,
      windowStart: summary.windowStart,
      windowEnd: summary.windowEnd,
      sampleCount: sampleCount,
      p50Ms: finite(p50Ms),
      p95Ms: finite(p95Ms),
      meanMs: finite(meanMs),
      hitchRatio: finite(hitchRatio),
      totalHitchMs: finite(totalHitchMs),
      totalAnimMs: finite(totalAnimMs),
      peakMemoryMB: finite(peakMemoryMB),
      source: summary.source.rawValue,
      raw: withoutNonFinite(raw),
      appVersion: summary.appVersion,
      osVersion: summary.osVersion,
      deviceModel: summary.deviceModel
    )
  }
}
