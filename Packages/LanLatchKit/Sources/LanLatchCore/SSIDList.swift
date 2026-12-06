import Foundation

/// Converts between the Wi-Fi names a user types (comma separated) and the list a rule stores.
public enum SSIDList {
    /// Trims each name, drops empties and duplicates, keeps order.
    public static func parse(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    public static func format(_ ssids: [String]) -> String { ssids.joined(separator: ", ") }
}
