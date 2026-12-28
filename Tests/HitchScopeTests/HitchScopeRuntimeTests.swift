import XCTest

@testable import HitchScope

final class HitchScopeRuntimeTests: XCTestCase {
  func testReportStateRejectsUndeclaredDomain() async {
    let runtime = HitchScopeRuntime()
    await runtime.setDeclaredDomainsForTesting(["com.app.screen"])

    await runtime.reportState(
      domain: "com.app.never-declared", label: "X", stableMetadata: [:], volatileMetadata: [:])

    let reason = await runtime.lastRejectionReason
    XCTAssertEqual(reason, "undeclaredDomain")
  }

  func testReportStateRejectsEmptyStringLabel() async {
    let runtime = HitchScopeRuntime()
    await runtime.setDeclaredDomainsForTesting(["com.app.screen"])

    await runtime.reportState(
      domain: "com.app.screen", label: "", stableMetadata: [:], volatileMetadata: [:])

    let reason = await runtime.lastRejectionReason
    XCTAssertEqual(reason, "emptyLabel")
  }

  func testReportStateAllowsNilLabelToClearState() async {
    let runtime = HitchScopeRuntime()
    await runtime.setDeclaredDomainsForTesting(["com.app.screen"])

    await runtime.reportState(
      domain: "com.app.screen", label: nil, stableMetadata: [:], volatileMetadata: [:])

    let reason = await runtime.lastRejectionReason
    XCTAssertNil(reason, "nil label clears state and should pass both guards")
  }

  func testReportStatePassesGuardsForDeclaredDomainAndNonEmptyLabel() async {
    let runtime = HitchScopeRuntime()
    await runtime.setDeclaredDomainsForTesting(["com.app.screen"])

    await runtime.reportState(
      domain: "com.app.screen", label: "Checkout", stableMetadata: [:], volatileMetadata: [:])

    let reason = await runtime.lastRejectionReason
    XCTAssertNil(reason)
  }

  /// The server rejects a metric batch whose state domain or label is over
  /// 256 characters, so both are cut to 256, and declared domains the same
  /// way so they still match.
  func testLongDomainAndLabelAreTruncated() async {
    let longDomain = "com.app." + String(repeating: "d", count: 300)
    let longLabel = String(repeating: "é", count: 200) + String(repeating: "👍", count: 100)
    let runtime = HitchScopeRuntime()
    await runtime.setDeclaredDomainsForTesting([longDomain])
    await runtime.recordAppliedStatesForTesting()

    await runtime.reportState(
      domain: longDomain, label: longLabel, stableMetadata: [:], volatileMetadata: [:])

    let reason = await runtime.lastRejectionReason
    XCTAssertNil(reason, "the truncated domain matches the truncated declaration")
    let applied = await runtime.appliedStateLog
    let expectedDomain = String(longDomain.prefix(256))
    // 200 "é" plus 28 two-unit emoji: 256 UTF-16 units, never half an emoji.
    let expectedLabel = String(repeating: "é", count: 200) + String(repeating: "👍", count: 28)
    XCTAssertEqual(applied, ["\(expectedDomain)=\(expectedLabel)"])
    XCTAssertEqual(
      HitchScopeRuntime.truncatedStateName("short", kind: "label"), "short", "short names untouched"
    )
  }

  func testNonFiniteMetricValuesAreLeftOut() {
    let event = MetricAggregateMapper.map(
      MetricAggregateSummary(
        states: [], windowStart: Date(), windowEnd: Date(),
        kind: .hitchTime(ratio: .nan, totalHitchMs: .infinity, totalAnimationMs: 50)))

    XCTAssertNil(event.hitchRatio)
    XCTAssertNil(event.totalHitchMs)
    XCTAssertEqual(event.totalAnimMs, 50)
    XCTAssertNil(event.raw["ratio"])
    XCTAssertNil(event.raw["totalHitchTime"])
    XCTAssertEqual(event.raw["totalAnimationTime"], .double(50))
    XCTAssertNoThrow(try JSONEncoder().encode(event))
  }

  func testUpdateVolatileMetadataRejectsUndeclaredDomain() async {
    let runtime = HitchScopeRuntime()
    await runtime.setDeclaredDomainsForTesting(["com.app.screen"])

    await runtime.updateVolatileMetadata(domain: "com.app.never-declared", metadata: [:])

    let reason = await runtime.lastRejectionReason
    XCTAssertEqual(reason, "undeclaredDomain")
  }
}
