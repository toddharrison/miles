import Foundation

/// Edits to the text of a query that the app's controls make, so the search box stays the one source of truth
/// (ADR 0009). The sort menu writes a `sort:` term rather than sorting on its own (UI-17).
public enum QueryText {
    /// The query with its `sort:` terms replaced by `sort`, or removed when it is nil. Quoted text is left alone.
    public static func withSort(_ query: String, _ sort: QuerySort?) -> String {
        var terms = tokens(query).filter { !$0.lowercased().hasPrefix("sort:") }
        if let sort { terms.append("sort:" + (sort.descending ? "-" : "") + sort.key.rawValue) }
        return terms.joined(separator: " ")
    }

    /// The sort a query asks for, or nil when it has none or does not parse.
    public static func sort(in query: String) -> QuerySort? { (try? QueryParser.parse(query))?.sort }

    /// Whitespace-separated terms, keeping quoted text (with its spaces) inside one term.
    static func tokens(_ query: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quoted = false
        for c in query {
            if c == "\"" { quoted.toggle() }
            if c.isWhitespace && !quoted {
                if !current.isEmpty { result.append(current); current = "" }
            } else {
                current.append(c)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
