import Foundation

/// Whether the running app is a development build (run from Xcode), so its
/// metric reports can be flagged and kept out of release comparisons.
enum BuildEnvironment {
  /// Read once, on first use. The bridge first touches it from its own
  /// task, so the profile is never read on the main thread.
  static let isDevelopmentBuild: Bool = {
    #if targetEnvironment(simulator)
      let isSimulator = true
    #else
      let isSimulator = false
    #endif
    return isDevelopmentBuild(
      isSimulator: isSimulator, provisioningProfile: embeddedProvisioningProfile())
  }()

  /// A simulator build, or a device build whose provisioning profile allows
  /// a debugger to attach (`get-task-allow`). App Store builds have no
  /// profile; TestFlight, ad hoc and enterprise profiles don't allow it.
  static func isDevelopmentBuild(isSimulator: Bool, provisioningProfile: Data?) -> Bool {
    if isSimulator { return true }
    guard let provisioningProfile else { return false }
    return profileAllowsDebugging(provisioningProfile)
  }

  /// `embedded.mobileprovision` is a signed CMS envelope around a plain XML
  /// property list; the plist is read straight out of it.
  static func profileAllowsDebugging(_ profile: Data) -> Bool {
    guard let start = profile.range(of: Data("<?xml".utf8)),
      let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex),
      let plist = try? PropertyListSerialization.propertyList(
        from: profile[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
      let entitlements = plist["Entitlements"] as? [String: Any]
    else { return false }
    return entitlements["get-task-allow"] as? Bool ?? false
  }

  /// Only a report recorded on the running version is flagged: one from an
  /// earlier App Store version delivered after installing a development
  /// build still counts. A report without a version is taken as current.
  static func shouldFlagReport(
    appVersion reportAppVersion: String?, isDevelopmentBuild: Bool, runningAppVersion: String
  ) -> Bool {
    guard isDevelopmentBuild else { return false }
    guard let reportAppVersion else { return true }
    return reportAppVersion == runningAppVersion
  }

  private static func embeddedProvisioningProfile() -> Data? {
    guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
    else { return nil }
    return try? Data(contentsOf: url)
  }
}
