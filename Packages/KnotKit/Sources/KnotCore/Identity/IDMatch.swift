/// The result of looking up a full ID or its ending.
public enum IDMatch<ID: Hashable & Sendable>: Hashable, Sendable {
    case notFound
    case unique(ID)
    /// All matching IDs in ascending order of their canonical descriptions.
    case ambiguous([ID])
}

public enum IDSuffix {
    public static let minimumIDSuffixLength = 8

    /// Accepts a suffix of the canonical UUID form, including a full UUID. Returns the
    /// lowercase spelling. Whitespace and omitted or misplaced hyphens are invalid.
    public static func normalize(_ query: String) -> String? {
        let template = "00000000-0000-0000-0000-000000000000"
        let length = query.utf8.count
        guard (minimumIDSuffixLength...template.utf8.count).contains(length) else { return nil }
        let padded = String(template.dropLast(length)) + query
        guard NoteID(padded) != nil else { return nil }
        return query.lowercased()
    }
}
