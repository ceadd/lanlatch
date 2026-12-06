import Foundation

/// Merges a freshly listed set of share names into a server's saved shares.
public enum ShareListMerge {
    /// Existing shares keep their `mountAtLaunch` value and order; new names are appended switched off.
    /// Saved shares absent from `fresh` are kept and reported in `missing`.
    public static func merge(existing: [Share], fresh: [String]) -> (shares: [Share], missing: Set<String>) {
        var shares = existing
        var known = Set(existing.map(\.name))
        for name in fresh where known.insert(name).inserted {
            shares.append(Share(name: name, mountAtLaunch: false))
        }
        let freshSet = Set(fresh)
        let missing = Set(existing.map(\.name)).subtracting(freshSet)
        return (shares, missing)
    }
}
