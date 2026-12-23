import Foundation

/// Merges a freshly listed set of share names into a server's saved shares.
public enum ShareListMerge {
    /// Existing shares keep their `mountAtLaunch` value and order; new names are appended switched off.
    /// Names compare case-insensitively, as SMB does: `media` renamed to `Media` is still the same share.
    /// Saved shares absent from `fresh` are kept and reported in `missing`.
    public static func merge(existing: [Share], fresh: [String]) -> (shares: [Share], missing: Set<String>) {
        var shares = existing
        var known = Set(existing.map { ShareName.key($0.name) })
        for name in fresh where known.insert(ShareName.key(name)).inserted {
            shares.append(Share(name: name, mountAtLaunch: false))
        }
        let freshSet = Set(fresh.map(ShareName.key))
        let missing = Set(existing.map(\.name).filter { !freshSet.contains(ShareName.key($0)) })
        return (shares, missing)
    }
}
