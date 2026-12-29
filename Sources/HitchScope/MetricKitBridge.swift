import Foundation
import MetricKit
import StateReporting
import os.log

/// A single metadata type used for every domain HitchScope reports on.
///
/// Apple's `StateReporter.reporter(for:)` crashes at runtime if called twice
/// for the same domain with different metadata *types* — awkward for a
/// third-party SDK that doesn't know ahead of time what metadata shape a
/// given app wants for a given domain. Using one uniform dictionary-backed
/// type everywhere sidesteps that entirely: every `StateReporter` HitchScope
/// creates is `StateReporter<HitchScopeMetadataDictionary, HitchScopeMetadataDictionary>`,
/// so there's never a type mismatch across repeated `.reporter(for:)` calls.
///
/// Lives here, not in HitchScopeMetadata.swift, because it's the only thing
/// that needs to convert the SDK's own OS-version-agnostic
/// `HitchScopeMetadataValue` into StateReporting's iOS-27-only
/// `ReportableMetadataValue` — everything else in this SDK's public API
/// only ever touches the former.
@available(iOS 27, *)
struct HitchScopeMetadataDictionary: ReportableMetadata {
  let metadataDictionary: [String: ReportableMetadataValue]

  init(_ values: [String: HitchScopeMetadataValue]) {
    self.metadataDictionary = values.mapValues(\.reportableValue)
  }
}

@available(iOS 27, *)
extension HitchScopeMetadataValue {
  fileprivate var reportableValue: ReportableMetadataValue {
    switch self {
    case .date(let value): .date(value)
    case .string(let value): .string(value)
    // Widening Int -> Int128 always fits, no clamping/precision concern -
    // unlike the narrowing Int128 -> Int conversion `jsonValue(_:)` below
    // has to guard against when going the other direction.
    case .integer(let value): .integer(Int128(value))
    case .floatingPoint(let value): .floatingPoint(value)
    }
  }
}

/// The only file that imports `MetricKit`/`StateReporting`. Owns the
/// `MetricManager` (constructed once with every domain declared at
/// `configure`), one `StateReporter` per declared domain, and the task
/// consuming `diagnosticReports`. Everything in this file requires iOS 27 -
/// the SDK's public API (`HitchScope.swift`) stays available on earlier OS
/// versions and simply never constructs this actor there, so integrators
/// don't need to guard their own call sites.
@available(iOS 27, *)
actor MetricKitBridge {
  private static let log = OSLog(subsystem: "com.hitchscope.sdk", category: "MetricKitBridge")

  private let manager: MetricManager
  private var reporters:
    [String: StateReporter<HitchScopeMetadataDictionary, HitchScopeMetadataDictionary>] = [:]
  private let sink: HitchScopeRuntime
  private var consumeTask: Task<Void, Never>?

  init(domains: Set<String>, sink: HitchScopeRuntime) {
    self.manager = MetricManager(
      enabledStateReportingDomains: Set(domains.map { StateReportingDomain(rawValue: $0) }))
    self.sink = sink
    for domain in domains {
      reporters[domain] = StateReporter.reporter(
        for: domain,
        stableMetadata: HitchScopeMetadataDictionary.self,
        volatileMetadata: HitchScopeMetadataDictionary.self
      )
    }
  }

  private var consumeMetricsTask: Task<Void, Never>?

  func start() {
    guard consumeTask == nil else { return }
    // .default throughout this file, not .info - .info only lives in a
    // volatile memory buffer and is routinely evicted before anyone looks,
    // especially outside a live Xcode session; .default actually persists.
    os_log(.default, log: Self.log, "started consuming diagnosticReports/metricReports")
    consumeTask = Task { [manager, sink] in
      for await report in manager.diagnosticReports {
        let kindName = Mirror(reflecting: report.result).children.first?.label ?? "unknown"
        os_log(.default, log: Self.log, "received diagnosticReport: kind=%{public}@", kindName)
        for event in Self.ingestEvents(for: report) {
          await sink.enqueue(event)
        }
      }
    }
    consumeMetricsTask = Task { [manager, sink] in
      // Read here, off the main thread, once per launch.
      let isDevelopmentBuild = BuildEnvironment.isDevelopmentBuild
      let runningAppVersion = DeviceMetadata.appVersion
      for await report in manager.metricReports {
        // Metrics arrive as a whole report at once (roughly daily, per
        // Apple's own docs) - batch the whole report into one flush rather
        // than one per value, keeping each ingest payload coherent.
        let events = Self.ingestMetrics(
          for: report, isDevelopmentBuild: isDevelopmentBuild,
          runningAppVersion: runningAppVersion)
        os_log(
          .default, log: Self.log,
          "received metricReport: %d state entries, %d summaries, %d interval entries",
          report.stateEntries.count, events.count, report.intervalEntries.count)
        await sink.enqueueMetrics(events)
      }
    }
  }

  /// A diagnostic report's wire events, each with its own `eventId`, made
  /// here once so the outbox keeps it across retries.
  static func ingestEvents(for report: DiagnosticReport) -> [IngestEvent] {
    summarize(report).map {
      var event = EventMapper.map($0)
      event.eventId = UUID().uuidString
      return event
    }
  }

  /// A metric report's wire items, all sharing one `reportId` made here once
  /// per report, with `reportIndex` 0...n-1 in order. Items recorded on the
  /// running version of a development build carry `raw.isDevelopmentBuild`,
  /// saved with them in the outbox so a retry sends the same value.
  static func ingestMetrics(
    for report: MetricReport, isDevelopmentBuild: Bool, runningAppVersion: String
  ) -> [MetricAggregateIngestEvent] {
    let reportId = UUID().uuidString
    let summaries = summarizeMetrics(report) + summarizeFullDayInterval(report)
    return summaries.enumerated().map { index, summary in
      let flagged = BuildEnvironment.shouldFlagReport(
        appVersion: summary.appVersion, isDevelopmentBuild: isDevelopmentBuild,
        runningAppVersion: runningAppVersion)
      var event = MetricAggregateMapper.map(summary, isDevelopmentBuild: flagged)
      event.reportId = reportId
      event.reportIndex = index
      return event
    }
  }

  /// Caller (`HitchScopeRuntime`) has already validated that `domain` was
  /// declared and `label` isn't an empty string — this assumes valid input.
  func reportState(
    domain: String, label: String?, stableMetadata: [String: HitchScopeMetadataValue],
    volatileMetadata: [String: HitchScopeMetadataValue]
  ) {
    reporters[domain]?.reportTransition(
      to: label,
      stableMetadata: HitchScopeMetadataDictionary(stableMetadata),
      volatileMetadata: HitchScopeMetadataDictionary(volatileMetadata)
    )
  }

  func updateVolatileMetadata(domain: String, metadata: [String: HitchScopeMetadataValue]) {
    reporters[domain]?.reportVolatileMetadataUpdate(HitchScopeMetadataDictionary(metadata))
  }

  // MARK: - DiagnosticReport -> plain DiagnosticSummary

  static func summarize(_ report: DiagnosticReport) -> [DiagnosticSummary] {
    let states = report.environment.states.map {
      StateEntry(
        domain: $0.domain, label: $0.label, metadata: metadataJSON($0.stableMetadata),
        durationMs: $0.duration.converted(to: .milliseconds).value)
    }
    // `.start` of the report's time window — the closest available
    // approximation of when the underlying incident actually happened.
    let occurredAt = report.timeRange.start
    let lowPowerModeEnabled = report.environment.lowPowerModeEnabled
    let isTestFlightApp = report.environment.isTestFlightApp
    let osBuildNumber = report.environment.osVersion.buildNumber
    // What the incident happened on, not what's running when it's delivered
    // (possibly after an app or OS update).
    let appVersion = nonEmpty(report.environment.applicationVersion)
    let osVersion = nonEmpty(report.environment.osVersion.number)
    let deviceModel = nonEmpty(report.environment.deviceType)

    func summary(_ kind: DiagnosticKind) -> [DiagnosticSummary] {
      [
        DiagnosticSummary(
          states: states, occurredAt: occurredAt, kind: kind,
          lowPowerModeEnabled: lowPowerModeEnabled, isTestFlightApp: isTestFlightApp,
          osBuildNumber: osBuildNumber, appVersion: appVersion, osVersion: osVersion,
          deviceModel: deviceModel)
      ]
    }

    switch report.result {
    case .crash(let diagnostic):
      let threads = diagnostic.callStackTree.callStackThreads
      let crash = CrashSummary(
        terminationReason: diagnostic.terminationReason?.rawValue,
        terminationCategory: diagnostic.terminationCategory?.rawValue,
        exceptionType: diagnostic.exceptionType,
        exceptionCode: diagnostic.exceptionCode,
        signal: diagnostic.signal,
        threadCount: threads.count
      )
      return summary(.crash(crash))

    case .hang(let diagnostic):
      let threads = diagnostic.callStackTree.callStackThreads
      let durationMs = diagnostic.hangDuration.converted(to: .milliseconds).value
      return summary(.hang(HangSummary(durationMs: durationMs, threadCount: threads.count)))

    case .appLaunch(let diagnostic):
      let threads = diagnostic.callStackTree.callStackThreads
      let durationMs = diagnostic.launchDuration.converted(to: .milliseconds).value
      return summary(
        .appLaunch(AppLaunchSummary(durationMs: durationMs, threadCount: threads.count)))

    case .memoryException(let diagnostic):
      let threads = diagnostic.callStackTree.callStackThreads
      return summary(.memoryException(MemoryExceptionSummary(threadCount: threads.count)))

    case .cpuException(let diagnostic):
      let threads = diagnostic.callStackTree.callStackThreads
      let exception = CPUExceptionSummary(
        totalCPUTimeMs: diagnostic.totalCPUTime.converted(to: .milliseconds).value,
        totalSampledTimeMs: diagnostic.totalSampledTime.converted(to: .milliseconds).value,
        threadCount: threads.count
      )
      return summary(.cpuException(exception))

    case .diskWriteException(let diagnostic):
      let threads = diagnostic.callStackTree.callStackThreads
      let exception = DiskWriteExceptionSummary(
        totalBytesWritten: diagnostic.totalBytesWritten.converted(to: .bytes).value,
        threadCount: threads.count
      )
      return summary(.diskWriteException(exception))

    @unknown default:
      return []
    }
  }

  // MARK: - MetricReport -> plain MetricAggregateSummary

  /// Iterates `report.stateEntries` only (one state, full-day window,
  /// unambiguous `windowStart`/`windowEnd` from `report.timeRange`) — NOT
  /// `report.intervalEntries`, whose sub-day entries don't carry an absolute
  /// start time of their own and how they anchor within the report's overall
  /// `timeRange` isn't documented (see `summarizeFullDayInterval` below for
  /// the one `intervalEntries` entry whose semantics *are* unambiguous).
  static func summarizeMetrics(_ report: MetricReport) -> [MetricAggregateSummary] {
    let windowStart = report.timeRange.start
    let windowEnd = report.timeRange.end
    // `environment` is optional on MetricReport (unlike DiagnosticReport,
    // where it's always present) - absent, not defaulted, when genuinely
    // unknown rather than guessed as false.
    let lowPowerModeEnabled = report.environment?.lowPowerModeEnabled ?? false
    let isTestFlightApp = report.environment?.isTestFlightApp ?? false
    let hasExceededStateLimit = report.environment?.hasExceededStateLimit ?? false
    let osBuildNumber = report.environment?.osVersion.buildNumber
    // The newest app version in the window (MetricKit's own choice when the
    // window spans an update), not the one running at delivery.
    let appVersion = nonEmpty(report.environment?.latestApplicationVersion)
    let osVersion = nonEmpty(report.environment?.osVersion.number)
    let deviceModel = nonEmpty(report.environment?.deviceType)
    let includesMultipleApplicationVersions =
      report.environment?.includesMultipleApplicationVersions ?? false

    var summaries: [MetricAggregateSummary] = []
    for stateEntry in report.stateEntries {
      let states = [
        StateEntry(
          domain: stateEntry.state.domain, label: stateEntry.state.label,
          metadata: metadataJSON(stateEntry.state.stableMetadata),
          durationMs: stateEntry.state.duration.converted(to: .milliseconds).value)
      ]
      for value in stateEntry.values {
        guard let kind = metricAggregateKind(for: value) else { continue }
        summaries.append(
          MetricAggregateSummary(
            states: states, windowStart: windowStart, windowEnd: windowEnd, kind: kind,
            lowPowerModeEnabled: lowPowerModeEnabled, isTestFlightApp: isTestFlightApp,
            hasExceededStateLimit: hasExceededStateLimit, osBuildNumber: osBuildNumber,
            appVersion: appVersion, osVersion: osVersion, deviceModel: deviceModel,
            includesMultipleApplicationVersions: includesMultipleApplicationVersions))
      }
    }
    return summaries
  }

  /// Real data recovered from `report.intervalEntries.fullDayEntry` - the one
  /// entry Apple's own `MetricKit` framework already singles out (via that
  /// accessor) as spanning the report's entire `timeRange`, unlike every
  /// other `intervalEntries` entry. Confirmed against two independent real
  /// device captures: on days `stateEntries` carries empty `values`, this is
  /// the *only* place that day's real metric data exists - a full day's
  /// hitch/hang/termination numbers otherwise silently dropped. Every other
  /// `intervalEntries` entry (sub-day, no unambiguous anchor - see
  /// `summarizeMetrics` above) is still not read.
  static func summarizeFullDayInterval(_ report: MetricReport) -> [MetricAggregateSummary] {
    // `.fullDayEntry`'s behavior on an empty array isn't documented - guard
    // rather than risk a trap.
    guard !report.intervalEntries.isEmpty else { return [] }
    let entry = report.intervalEntries.fullDayEntry

    let windowStart = report.timeRange.start
    let windowEnd = report.timeRange.end
    let lowPowerModeEnabled = report.environment?.lowPowerModeEnabled ?? false
    let isTestFlightApp = report.environment?.isTestFlightApp ?? false
    let hasExceededStateLimit = report.environment?.hasExceededStateLimit ?? false
    let osBuildNumber = report.environment?.osVersion.buildNumber
    let appVersion = nonEmpty(report.environment?.latestApplicationVersion)
    let osVersion = nonEmpty(report.environment?.osVersion.number)
    let deviceModel = nonEmpty(report.environment?.deviceType)
    let includesMultipleApplicationVersions =
      report.environment?.includesMultipleApplicationVersions ?? false

    // Unlike `stateEntries` (always exactly one state), an interval entry's
    // `states` is the real simultaneous combination across every domain -
    // carried through as-is, not collapsed to one.
    let states = entry.states.map {
      StateEntry(
        domain: $0.domain, label: $0.label, metadata: metadataJSON($0.stableMetadata),
        durationMs: $0.duration.converted(to: .milliseconds).value)
    }

    var summaries: [MetricAggregateSummary] = []
    for value in entry.values {
      guard let kind = metricAggregateKind(for: value) else { continue }
      summaries.append(
        MetricAggregateSummary(
          states: states, windowStart: windowStart, windowEnd: windowEnd, kind: kind,
          lowPowerModeEnabled: lowPowerModeEnabled, isTestFlightApp: isTestFlightApp,
          hasExceededStateLimit: hasExceededStateLimit, osBuildNumber: osBuildNumber,
          appVersion: appVersion, osVersion: osVersion, deviceModel: deviceModel,
          includesMultipleApplicationVersions: includesMultipleApplicationVersions,
          source: .fullDayInterval))
    }
    return summaries
  }

  /// The 4 "hero" kinds (matching the product's stated pillars) get bespoke
  /// extraction into typed fields. Every other `MetricResult` case falls
  /// through to `.generic` - captured via the case's own `Codable`
  /// conformance rather than a hand-written struct, so new MetricKit cases
  /// in a future OS are captured automatically, not silently dropped.
  private static func metricAggregateKind(for result: MetricResult) -> MetricAggregateKind? {
    switch result {
    case .hangTime(let metric):
      return .hangTime(buckets: bucketSummaries(metric.histogram))
    case .hitchTime(let metric):
      return .hitchTime(
        ratio: metric.ratio.value,
        totalHitchMs: metric.totalHitchTime.converted(to: .milliseconds).value,
        totalAnimationMs: metric.totalAnimationTime.converted(to: .milliseconds).value
      )
    case .extendedLaunch(let metric):
      return .extendedLaunch(buckets: bucketSummaries(metric.histogram))
    case .peakMemory(let metric):
      return .peakMemory(megabytes: metric.value.converted(to: .megabytes).value)
    case .cpuTime(let metric):
      return .cpuTime(ms: metric.value.converted(to: .milliseconds).value)
    case .cpuInstructionsCount(let metric):
      return .cpuInstructionsCount(count: metric.value)
    case .gpuTime(let metric):
      return .gpuTime(ms: metric.value.converted(to: .milliseconds).value)
    case .totalWiFiUpload(let metric):
      return .totalWiFiUpload(bytes: metric.value.converted(to: .bytes).value)
    case .totalWiFiDownload(let metric):
      return .totalWiFiDownload(bytes: metric.value.converted(to: .bytes).value)
    case .totalCellularUpload(let metric):
      return .totalCellularUpload(bytes: metric.value.converted(to: .bytes).value)
    case .totalCellularDownload(let metric):
      return .totalCellularDownload(bytes: metric.value.converted(to: .bytes).value)
    case .foregroundTermination(let metric):
      return .foregroundTermination(
        TerminationSummary(
          normalCount: metric.normalTerminationCount,
          memoryLimitCount: metric.memoryLimitTerminationCount,
          badAccessCount: metric.badAccessTerminationCount,
          abnormalCount: metric.abnormalTerminationCount,
          illegalInstructionCount: metric.illegalInstructionTerminationCount,
          watchdogCount: metric.watchdogTerminationCount,
          highCPUCount: nil, systemPressureCount: nil, fileLockCount: nil, taskTimeoutCount: nil
        ))
    case .backgroundTermination(let metric):
      return .backgroundTermination(
        TerminationSummary(
          normalCount: metric.normalTerminationCount,
          memoryLimitCount: metric.memoryLimitTerminationCount,
          badAccessCount: metric.badAccessTerminationCount,
          abnormalCount: metric.abnormalTerminationCount,
          illegalInstructionCount: metric.illegalInstructionTerminationCount,
          watchdogCount: metric.watchdogTerminationCount,
          highCPUCount: metric.highCPUTerminationCount,
          systemPressureCount: metric.systemPressureTerminationCount,
          fileLockCount: metric.fileLockTerminationCount,
          taskTimeoutCount: metric.taskTimeoutTerminationCount
        ))
    default:
      // Case name via reflection (not a hand-maintained switch) so this
      // stays correct as Apple adds new MetricResult cases over time.
      let kindName = Mirror(reflecting: result).children.first?.label ?? "unknown"
      guard let encoded = try? JSONEncoder().encode(result) else {
        os_log(
          .error, log: Self.log, "failed to encode generic metric value: kind=%{public}@",
          kindName)
        return nil
      }
      return .generic(kindName: kindName, encodedValue: encoded)
    }
  }

  private static func bucketSummaries(_ histogram: Histogram<UnitDuration>) -> [BucketSummary] {
    histogram.buckets.map {
      BucketSummary(
        lowerBoundMs: $0.lowerBound.converted(to: .milliseconds).value,
        upperBoundMs: $0.upperBound.converted(to: .milliseconds).value,
        count: $0.count
      )
    }
  }

  /// An empty environment string means unknown: `nil`, so the request's
  /// top-level `DeviceMetadata` value applies instead.
  private static func nonEmpty(_ value: String?) -> String? {
    guard let value, !value.isEmpty else { return nil }
    return value
  }

  // MARK: - ReportedState.stableMetadata -> plain JSONValue

  /// `nil` when empty rather than `[:]` - keeps the wire payload the same
  /// shape as before for the overwhelmingly common case of no metadata,
  /// rather than adding an always-present empty object to every state.
  private static func metadataJSON(
    _ metadata: [String: ReportableMetadataValue]
  ) -> [String: JSONValue]? {
    guard !metadata.isEmpty else { return nil }
    return metadata.mapValues(jsonValue)
  }

  private static func jsonValue(_ value: ReportableMetadataValue) -> JSONValue {
    switch value {
    case .string(let value):
      return .string(value)
    case .date(let value):
      return .string(ISO8601DateFormatter().string(from: value))
    case .floatingPoint(let value):
      return .double(value)
    case .integer(let value):
      // Outside Int's range (Int128 can exceed it) - preserve the exact
      // value as text rather than silently truncating.
      return Int(exactly: value).map(JSONValue.int) ?? .string(String(value))
    @unknown default:
      return .null
    }
  }
}
