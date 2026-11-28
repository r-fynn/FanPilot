/// Which source revision this binary was built from. `scripts/build_app.sh` rewrites `commit` with
/// `git rev-parse --short HEAD` (plus `-dirty` for a modified tree) before compiling and restores
/// this file afterwards, so the app and the `fanpilotd` of one bundle carry the same hash and a
/// stale helper can be spotted. Plain `swift build` keeps "dev".
public enum BuildStamp {
    public static let commit = "dev"

    /// Short hashes of the commits at which fanpilotd is identical to this build's (the last commit
    /// that touched helper code up to this one), so an app-only commit does not flag the helper as
    /// stale. Stamped by `scripts/build_app.sh`; empty when unknown.
    public static let helperCompatible: [String] = []
}
