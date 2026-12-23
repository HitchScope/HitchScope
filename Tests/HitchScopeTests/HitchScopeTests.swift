import XCTest

@testable import HitchScope

final class HitchScopeTests: XCTestCase {
  func testConfigureDoesNotCrash() {
    HitchScope.configure(apiKey: "test-key", trackedStates: ["com.hitchscope.tests.screen"])
  }

  /// The server groups reports by this value, so it must be a real release
  /// version ("0.0.4"), not empty or a placeholder.
  func testVersionIsASemanticVersion() {
    XCTAssertFalse(HitchScope.version.isEmpty)
    XCTAssertNotNil(
      HitchScope.version.wholeMatch(of: /\d+\.\d+\.\d+/),
      "\(HitchScope.version) isn't an x.y.z version")
  }
}
