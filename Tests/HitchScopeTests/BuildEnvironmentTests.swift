import XCTest

@testable import HitchScope

final class BuildEnvironmentTests: XCTestCase {
  /// A stand-in for `embedded.mobileprovision`: the XML plist wrapped in
  /// binary bytes, as the real CMS envelope wraps it.
  private func profile(getTaskAllow: Bool?) -> Data {
    let entitlement =
      getTaskAllow.map { "<key>get-task-allow</key>\($0 ? "<true/>" : "<false/>")" } ?? ""
    let plist = """
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0">
      <dict>
        <key>Name</key><string>Example Profile</string>
        <key>Entitlements</key>
        <dict>
          <key>application-identifier</key><string>ABCDE12345.com.example.app</string>
          \(entitlement)
        </dict>
      </dict>
      </plist>
      """
    return Data([0x30, 0x80, 0x06, 0x09]) + Data(plist.utf8) + Data([0x00, 0xA0, 0x82])
  }

  // MARK: - Profile parsing

  func testDevelopmentProfileIsADevelopmentBuild() {
    XCTAssertTrue(
      BuildEnvironment.isDevelopmentBuild(
        isSimulator: false, provisioningProfile: profile(getTaskAllow: true)))
  }

  func testDistributionProfileIsNotADevelopmentBuild() {
    // TestFlight, App Store, ad hoc and enterprise profiles.
    XCTAssertFalse(
      BuildEnvironment.isDevelopmentBuild(
        isSimulator: false, provisioningProfile: profile(getTaskAllow: false)))
    XCTAssertFalse(
      BuildEnvironment.isDevelopmentBuild(
        isSimulator: false, provisioningProfile: profile(getTaskAllow: nil)))
  }

  func testMissingProfileIsNotADevelopmentBuild() {
    // App Store installs carry no embedded profile.
    XCTAssertFalse(
      BuildEnvironment.isDevelopmentBuild(isSimulator: false, provisioningProfile: nil))
  }

  func testUnreadableProfileIsNotADevelopmentBuild() {
    XCTAssertFalse(
      BuildEnvironment.isDevelopmentBuild(
        isSimulator: false, provisioningProfile: Data([0x30, 0x80, 0x00])))
  }

  func testSimulatorIsADevelopmentBuild() {
    XCTAssertTrue(BuildEnvironment.isDevelopmentBuild(isSimulator: true, provisioningProfile: nil))
  }

  // MARK: - Version rule

  func testReportFromTheRunningVersionOfADevelopmentBuildIsFlagged() {
    XCTAssertTrue(
      BuildEnvironment.shouldFlagReport(
        appVersion: "2.1", isDevelopmentBuild: true, runningAppVersion: "2.1"))
  }

  func testReportWithoutAVersionOnADevelopmentBuildIsFlagged() {
    XCTAssertTrue(
      BuildEnvironment.shouldFlagReport(
        appVersion: nil, isDevelopmentBuild: true, runningAppVersion: "2.1"))
  }

  func testReportFromAnEarlierVersionIsNotFlagged() {
    XCTAssertFalse(
      BuildEnvironment.shouldFlagReport(
        appVersion: "2.0", isDevelopmentBuild: true, runningAppVersion: "2.1"))
  }

  func testReleaseBuildNeverFlags() {
    XCTAssertFalse(
      BuildEnvironment.shouldFlagReport(
        appVersion: "2.1", isDevelopmentBuild: false, runningAppVersion: "2.1"))
    XCTAssertFalse(
      BuildEnvironment.shouldFlagReport(
        appVersion: nil, isDevelopmentBuild: false, runningAppVersion: "2.1"))
  }

  // MARK: - Mapper

  func testMapperAddsTheFlagOnlyWhenAsked() {
    let summary = MetricAggregateSummary(
      states: [], windowStart: Date(), windowEnd: Date(), kind: .peakMemory(megabytes: 100))

    XCTAssertEqual(
      MetricAggregateMapper.map(summary, isDevelopmentBuild: true).raw["isDevelopmentBuild"],
      .bool(true))
    XCTAssertNil(MetricAggregateMapper.map(summary).raw["isDevelopmentBuild"])
  }
}
