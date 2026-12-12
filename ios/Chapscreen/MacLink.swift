import Foundation

/// A link that opens Chapscreen on one Mac: `chapscreen://mac?name=<name>`, where the name is the
/// Mac's name in macs.json, which is its label in chapscreen's config ("Studio", or "Studio · Alex" for
/// an account). A link with no name opens the list of Macs.
struct MacLink: Equatable {
    /// The Mac the link names, or nil when it names none.
    let name: String?

    /// nil for any URL that isn't a Chapscreen Mac link.
    init?(_ url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "chapscreen", parts.host?.lowercased() == "mac" else { return nil }
        let name = parts.queryItems?.first { $0.name == "name" }?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = name?.isEmpty == false ? name : nil
    }

    /// Whether `macName`, a name from macs.json, is the Mac this link names. Case doesn't matter.
    func names(_ macName: String) -> Bool {
        guard let name else { return false }
        return macName.compare(name, options: .caseInsensitive) == .orderedSame
    }
}
