import Foundation

/// Hands the public calls to the runtime one at a time, in the order they
/// were made. Each call used to start its own `Task`, and Swift doesn't run
/// those in creation order: a `reportState` right after `configure` could
/// reach the runtime before `start` and be dropped as an undeclared domain,
/// and quick A → B navigation could leave A active.
///
/// `send` is synchronous and never blocks, so the public API stays that way.
/// `start` hands its slow work (key check, flush) to tasks of its own, so it
/// doesn't hold up the state calls queued behind it.
final class CommandQueue: Sendable {
  enum Command: Sendable {
    case configure(apiKey: String, trackedStates: Set<String>)
    case reportState(
      domain: String, label: String?, stableMetadata: [String: HitchScopeMetadataValue],
      volatileMetadata: [String: HitchScopeMetadataValue])
    case updateVolatileMetadata(domain: String, metadata: [String: HitchScopeMetadataValue])
    /// Resumed once every command sent before it has been applied.
    case barrier(CheckedContinuation<Void, Never>)
  }

  static let shared = CommandQueue(runtime: .shared)

  private let continuation: AsyncStream<Command>.Continuation

  // Not private: tests pair a fresh queue with a fresh runtime.
  init(runtime: HitchScopeRuntime) {
    let (stream, continuation) = AsyncStream.makeStream(of: Command.self)
    self.continuation = continuation
    Task {
      for await command in stream {
        await Self.apply(command, to: runtime)
      }
    }
  }

  deinit {
    continuation.finish()
  }

  func send(_ command: Command) {
    continuation.yield(command)
  }

  /// Test-only: returns once every command sent so far has been applied.
  func waitUntilApplied() async {
    await withCheckedContinuation { send(.barrier($0)) }
  }

  private static func apply(_ command: Command, to runtime: HitchScopeRuntime) async {
    switch command {
    case .configure(let apiKey, let trackedStates):
      await runtime.start(apiKey: apiKey, trackedStates: trackedStates)
    case .reportState(let domain, let label, let stableMetadata, let volatileMetadata):
      await runtime.reportState(
        domain: domain, label: label, stableMetadata: stableMetadata,
        volatileMetadata: volatileMetadata)
    case .updateVolatileMetadata(let domain, let metadata):
      await runtime.updateVolatileMetadata(domain: domain, metadata: metadata)
    case .barrier(let continuation):
      continuation.resume()
    }
  }
}
