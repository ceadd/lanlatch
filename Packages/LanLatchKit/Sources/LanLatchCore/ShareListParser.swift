import Foundation

public enum ShareListParser {
    private static let types: Set<String> = ["Disk", "Pipe", "Printer", "Device"]
    private static let nameWidth = 48, typeWidth = 8
    private static let fallback = try! NSRegularExpression(pattern: #"^(.{48,}?)(Disk|Pipe|Printer|Device)(\s|$)"#)

    /// Parses `smbutil view` output: disk shares only, `$`-suffixed (hidden/admin) excluded, original order.
    /// smbutil prints rows as `%-48s%-8s%s` (byte-padded), so rows are read by byte column.
    public static func parse(_ output: String) -> [String] {
        let lines = output.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        guard let dash = lines.firstIndex(where: { $0.hasPrefix("---") }) else { return [] }
        var shares: [String] = []
        for line in lines[(dash + 1)...] {
            let text = String(line)
            if text.range(of: #"^\s*\d+\s+shares?\s+listed"#, options: .regularExpression) != nil { break }
            guard let (name, type) = columns(text), type == "Disk" else { continue }
            if !name.isEmpty && !name.hasSuffix("$") { shares.append(name) }
        }
        return shares
    }

    private static func columns(_ line: String) -> (name: String, type: String)? {
        let bytes = Array(line.utf8)
        if bytes.count >= nameWidth {
            let typeEnd = min(bytes.count, nameWidth + typeWidth)
            let type = String(decoding: bytes[nameWidth..<typeEnd], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if types.contains(type) {
                let name = String(decoding: bytes[0..<nameWidth], as: UTF8.self).trimmingCharacters(in: .whitespaces)
                return (name, type)
            }
            // Longer name pushed the type column out: type follows the name directly.
            let range = NSRange(line.startIndex..., in: line)
            if let m = fallback.firstMatch(in: line, range: range),
               let n = Range(m.range(at: 1), in: line), let t = Range(m.range(at: 2), in: line) {
                return (String(line[n]).trimmingCharacters(in: .whitespaces), String(line[t]))
            }
            return nil
        }
        // Short line (e.g. no comment, shorter than a full row): split on the last 2+ space gap.
        let r = NSRange(line.startIndex..., in: line)
        guard let m = shortRow.firstMatch(in: line, range: r),
              let n = Range(m.range(at: 1), in: line), let t = Range(m.range(at: 2), in: line) else { return nil }
        return (String(line[n]), String(line[t]))
    }

    private static let shortRow = try! NSRegularExpression(pattern: #"^(.+?)\s+(Disk|Pipe|Printer|Device)\s*$"#)
}
