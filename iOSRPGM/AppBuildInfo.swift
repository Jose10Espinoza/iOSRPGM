import Foundation

/// The "Build N" number shown in Settings, and the single source of
/// truth for it.
///
/// MANUAL — bump once per build. The number is the build label, which
/// counts Actions runs (build 60 was GitHub run #79); it is NOT the
/// GitHub run number, so it cannot be derived from the CI run.
/// The CI workflow stamps CFBundleVersion from this constant (see
/// .github/workflows/build-ipa.yml, "Stamp build number"), and
/// Settings reads the stamped bundle value first, so the number on
/// screen is the build that was actually produced. If the stamp ever
/// fails, the bundle carries the Xcode project default ("1") and
/// Settings falls back to this constant instead.
enum AppBuildInfo {
    /// The current build label. Bump by 1 for every build.
    static let buildNumber = 113

    /// "Build 63" — the label as Jose sees it.
    static var buildLabel: String { "Build \(buildNumber)" }

    /// The build number as stamped into the built bundle
    /// (CFBundleVersion), or nil when the bundle was not stamped
    /// (local builds, or a stamp failure). "1" is the Xcode project
    /// default and means unstamped, never a real build number.
    static var bundleBuildNumber: Int? {
        guard let raw = Bundle.main.infoDictionary?["CFBundleVersion"] as? String,
              let value = Int(raw), value > 1 else { return nil }
        return value
    }

    /// The number Settings displays. Prefers the stamped bundle
    /// value (the build that was actually produced); falls back to
    /// the constant when the bundle is unstamped.
    static var displayedBuildNumber: Int { bundleBuildNumber ?? buildNumber }

    /// "Build 63" for Settings.
    static var displayedBuildLabel: String { "Build \(displayedBuildNumber)" }
}
