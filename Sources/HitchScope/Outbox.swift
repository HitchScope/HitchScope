import Foundation
import os.log

/// One unsent upload: either a diagnostic-events batch or a metric-aggregates
/// batch, with the device metadata captured when it was enqueued (so a batch
/// sent after an app update still reports the version it was recorded on).
struct OutboxBatch: Codable, Sendable {
  enum Payload: Codable, Sendable {
    case events([IngestEvent])
    case metrics([MetricAggregateIngestEvent])
  }

  let createdAt: Date
  let appVersion: String
  let osVersion: String
  let deviceModel: String
  let payload: Payload
  /// `HitchScope.version` when the batch was saved. Nil for batches saved by
  /// an SDK older than the field, which still decode and send without it.
  var sdkVersion: String? = nil

  var count: Int {
    switch payload {
    case .events(let events): events.count
    case .metrics(let metrics): metrics.count
    }
  }

  /// The batch minus its first `n` items — what's left after a partial send,
  /// where `IngestClient.Outcome.sentCount` is the prefix the server accepted.
  func droppingFirst(_ n: Int) -> OutboxBatch {
    let payload: Payload =
      switch payload {
      case .events(let events): .events(Array(events.dropFirst(n)))
      case .metrics(let metrics): .metrics(Array(metrics.dropFirst(n)))
      }
    return OutboxBatch(
      createdAt: createdAt, appVersion: appVersion, osVersion: osVersion,
      deviceModel: deviceModel, payload: payload, sdkVersion: sdkVersion)
  }
}

/// Unsent batches, one JSON file per batch in Application Support/HitchScope/
/// Outbox (excluded from backup), so they survive the app quitting before the
/// server accepts them. Written before the first send, removed after a 2xx.
///
/// Kept in memory too, loaded once at init: the files are only there for the
/// next launch. If the directory can't be written, batches still live in
/// memory for this run, as before persistence existed.
///
/// Not thread-safe — owned and only touched by `HitchScopeRuntime`'s actor.
final class Outbox {
  struct Entry {
    let id: String
    var batch: OutboxBatch
    var byteCount: Int
  }

  static let defaultMaxAge: TimeInterval = 7 * 24 * 60 * 60
  static let defaultMaxBytes = 2 * 1024 * 1024

  private static let log = OSLog(subsystem: "com.hitchscope.sdk", category: "HitchScope")

  private let directory: URL?
  private let maxAge: TimeInterval
  private let maxBytes: Int
  private let now: () -> Date
  private let encoder = JSONEncoder()
  /// Oldest first — the order they're sent and dropped in.
  private(set) var entries: [Entry] = []

  static func defaultDirectory() -> URL? {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
      .appendingPathComponent("HitchScope/Outbox", isDirectory: true)
  }

  init(
    directory: URL?, maxAge: TimeInterval = Outbox.defaultMaxAge,
    maxBytes: Int = Outbox.defaultMaxBytes, now: @escaping () -> Date = Date.init
  ) {
    self.directory = directory
    self.maxAge = maxAge
    self.maxBytes = maxBytes
    self.now = now
    loadFromDisk()
    enforceLimits()
  }

  func add(_ batch: OutboxBatch) {
    guard batch.count > 0 else { return }
    let id = "\(Int64(batch.createdAt.timeIntervalSince1970 * 1000))-\(UUID().uuidString)"
    let byteCount = write(batch, id: id)
    entries.append(Entry(id: id, batch: batch, byteCount: byteCount))
    enforceLimits()
  }

  /// Drops the first `count` items of a batch after the server accepted
  /// them, removing the batch entirely once nothing's left. No-op if the
  /// batch was already dropped (for example by the cap while it was in flight).
  func markSent(_ count: Int, of id: String) {
    guard count > 0, let index = entries.firstIndex(where: { $0.id == id }) else { return }
    let remaining = entries[index].batch.droppingFirst(count)
    if remaining.count == 0 {
      remove(id)
    } else {
      entries[index].batch = remaining
      entries[index].byteCount = write(remaining, id: id)
    }
  }

  func remove(_ id: String) {
    entries.removeAll { $0.id == id }
    guard let directory else { return }
    try? FileManager.default.removeItem(at: fileURL(for: id, in: directory))
  }

  /// Drops batches older than `maxAge`, then the oldest until the total is
  /// within `maxBytes`. The newest batch is always kept, even on its own
  /// over the cap, so a large metric report still gets sent.
  private func enforceLimits() {
    let cutoff = now().addingTimeInterval(-maxAge)
    for entry in entries where entry.batch.createdAt < cutoff {
      os_log(.default, log: Self.log, "outbox: dropping a batch older than the age limit")
      remove(entry.id)
    }
    while entries.count > 1, entries.reduce(0, { $0 + $1.byteCount }) > maxBytes {
      os_log(.default, log: Self.log, "outbox: over the size limit, dropping the oldest batch")
      remove(entries[0].id)
    }
  }

  /// Returns the encoded size. A failed write is logged, not fatal: the batch
  /// stays in memory and is still sent this run.
  private func write(_ batch: OutboxBatch, id: String) -> Int {
    let data: Data
    do {
      data = try encoder.encode(batch)
    } catch {
      os_log(
        .error, log: Self.log, "outbox: couldn't encode a batch: %{public}@",
        String(describing: error))
      return 0
    }
    guard let directory else { return data.count }
    do {
      try createDirectoryIfNeeded(directory)
      try data.write(to: fileURL(for: id, in: directory), options: .atomic)
    } catch {
      os_log(
        .error, log: Self.log, "outbox: couldn't save a batch, keeping it in memory: %{public}@",
        String(describing: error))
    }
    return data.count
  }

  private func createDirectoryIfNeeded(_ directory: URL) throws {
    guard !FileManager.default.fileExists(atPath: directory.path) else { return }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var excluded = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try excluded.setResourceValues(values)
  }

  private func loadFromDisk() {
    guard let directory,
      let urls = try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil)
    else { return }
    let decoder = JSONDecoder()
    for url in urls where url.pathExtension == "json" {
      let id = url.deletingPathExtension().lastPathComponent
      guard let data = try? Data(contentsOf: url),
        let batch = try? decoder.decode(OutboxBatch.self, from: data)
      else {
        // Unreadable (truncated, or written by an incompatible SDK version):
        // it can never be sent, so don't let it take up the cap.
        try? FileManager.default.removeItem(at: url)
        continue
      }
      entries.append(Entry(id: id, batch: batch, byteCount: data.count))
    }
    entries.sort { ($0.batch.createdAt, $0.id) < ($1.batch.createdAt, $1.id) }
  }

  private func fileURL(for id: String, in directory: URL) -> URL {
    directory.appendingPathComponent(id).appendingPathExtension("json")
  }
}
