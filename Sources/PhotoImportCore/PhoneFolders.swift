import Foundation

/// Each phone has its own folder, named after the phone.
public enum PhoneFolders {
    /// `taken` is the folder name every phone has so far, by phone ID. Two
    /// phones with the same name get different folders.
    public static func name(for phone: String, id: String, taken: [String: String]) -> String {
        var clean = String(phone.map { "/:\\".contains($0) || $0.isNewline ? "-" : $0 }).trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasPrefix(".") { clean.removeFirst() }
        if clean.isEmpty { clean = "iPhone" }
        let others = Set(taken.filter { $0.key != id }.values.map { $0.lowercased() })
        // Keep a numbered name once given, even if the other phone has gone.
        if let mine = taken[id], mine.hasPrefix(clean + " ("), !others.contains(mine.lowercased()) { return mine }
        var name = clean, n = 2
        while others.contains(name.lowercased()) { name = "\(clean) (\(n))"; n += 1 }
        return name
    }

    /// The ID of the first phone ever imported from, if there is one.
    public static func firstPhone(dataFolder: URL) -> String? {
        guard let text = try? String(contentsOf: dataFolder.appendingPathComponent(Record.fileName), encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n").dropFirst()
        return lines.lazy.map { $0.split(separator: "\t", omittingEmptySubsequences: false) }.first { $0.count == 7 && !$0[1].hasPrefix(Cameras.idPrefix) }.map { String($0[1]) }
    }
}
