/// Whether the installed helper still matches this app. Pure so it can be tested; lives outside
/// FanPilotKit on purpose, because a change to FanPilotKit would itself count as a helper change.
public enum HelperFreshness {
    /// - Parameters:
    ///   - app: this app's `BuildStamp.commit`.
    ///   - helperBuild: the `build` the installed helper reported in `hello` (nil: predates the stamp).
    ///   - compatible: `BuildStamp.helperCompatible`, the commits whose fanpilotd is identical to this one's.
    public static func isStale(app: String, helperBuild: String?, compatible: [String]) -> Bool {
        guard app != "dev" else { return false }
        guard let build = helperBuild else { return true }
        if build == "dev" || build == app { return false }
        // A dirty helper has uncommitted code in it: only the app's exact stamp vouches for it.
        guard !build.hasSuffix("-dirty") else { return true }
        // Old builds carry no list: plain equality, which failed above.
        guard !compatible.isEmpty else { return true }
        // Prefix match in either direction tolerates different abbreviation lengths.
        return !compatible.contains { $0.hasPrefix(build) || build.hasPrefix($0) }
    }
}
