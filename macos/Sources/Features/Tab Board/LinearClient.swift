import Foundation
import SwiftUI

/// A Linear issue as shown in the tab board.
struct LinearIssue: Equatable {
    struct Status: Equatable, Decodable {
        let id: String
        let name: String
        let type: String
        let color: String?
        let position: Double
    }

    struct Project: Equatable, Decodable {
        let id: String
        let name: String
        let color: String?
    }

    let id: String
    let identifier: String
    let title: String
    let url: URL?
    let status: Status
    let workflow: [Status]
    let project: Project?
    let pullRequests: [URL]
}

/// Looks up Linear issues by identifier (e.g. `PRO-5740`) for the tab board.
///
/// The API key is read from `~/.config/ghostty/linear-api-key`, or else from the key that
/// `edda linear connect` saves in `~/.config/edda/linear.json`. Without a key every lookup
/// returns nil and issue tabs are grouped under "Unknown status". Results are cached for
/// the lifetime of the app and refreshed every few minutes.
@MainActor
final class LinearClient {
    static let shared = LinearClient()

    /// Matches Linear identifiers such as `PRO-5740` or `cor-1756`.
    nonisolated private static let identifierPattern = try? NSRegularExpression(pattern: "\\b([A-Za-z]{2,10})-(\\d{1,6})\\b")

    private struct CacheEntry {
        let issue: LinearIssue?
        let date: Date
    }

    private var cache: [String: CacheEntry] = [:]
    private var reads: [String: UUID] = [:]
    private var writes: Set<String> = []
    private let refreshInterval: TimeInterval = 30
    private var apiKeyCache: (key: String?, date: Date)?

    /// Called on the main thread whenever a lookup finishes.
    var onUpdate: (() -> Void)?

    private static var configURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
    }

    private var apiKey: String? {
        if let apiKeyCache, Date().timeIntervalSince(apiKeyCache.date) < 30 {
            return apiKeyCache.key
        }

        let key = Self.ghosttyKey() ?? Self.eddaKey()
        apiKeyCache = (key, Date())
        return key
    }

    private static func ghosttyKey() -> String? {
        let url = configURL.appendingPathComponent("ghostty/linear-api-key")
        return usable((try? String(contentsOf: url, encoding: .utf8)))
    }

    private static func eddaKey() -> String? {
        let url = configURL.appendingPathComponent("edda/linear.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return usable(json["key"] as? String)
    }

    private static func usable(_ key: String?) -> String? {
        guard let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Finds the first Linear-looking identifier in the given strings, uppercased.
    nonisolated static func identifier(in candidates: [String?]) -> String? {
        guard let identifierPattern else { return nil }
        for candidate in candidates {
            guard let candidate else { continue }
            let range = NSRange(candidate.startIndex..., in: candidate)
            guard let match = identifierPattern.firstMatch(in: candidate, range: range),
                  let matchRange = Range(match.range, in: candidate) else { continue }
            return candidate[matchRange].uppercased()
        }

        return nil
    }

    /// Returns the cached issue and schedules a fetch when it is missing or stale.
    func issue(_ identifier: String) -> LinearIssue? {
        let entry = cache[identifier]
        let isStale = entry.map { Date().timeIntervalSince($0.date) > refreshInterval } ?? true
        if isStale {
            fetch(identifier)
        }

        return entry?.issue
    }

    func isMoving(_ identifier: String) -> Bool {
        writes.contains(identifier)
    }

    func isFetching(_ identifier: String) -> Bool {
        reads[identifier] != nil
    }

    func move(_ issue: LinearIssue, to status: LinearIssue.Status) async -> Bool {
        let identifier = issue.identifier
        guard issue.workflow.contains(status), issue.status.id != status.id,
              !writes.contains(identifier), let apiKey else { return false }

        writes.insert(identifier)
        reads.removeValue(forKey: identifier)
        onUpdate?()
        defer {
            writes.remove(identifier)
            onUpdate?()
        }

        let query = """
        mutation($id: String!, $stateID: String!) {
          issueUpdate(id: $id, input: {stateId: $stateID}) {
            success
            issue { \(Self.issueFields) }
          }
        }
        """
        guard let data = await request(query, variables: ["id": issue.id, "stateID": status.id], key: apiKey),
              let payload = data["issueUpdate"] as? [String: Any],
              payload["success"] as? Bool == true,
              let updated = Self.parse(payload["issue"]),
              updated.id == issue.id, updated.status.id == status.id else { return false }

        cache[identifier] = CacheEntry(issue: updated, date: Date())
        return true
    }

    private static let issueFields = """
    id identifier title url
    state { id name type color position }
    project { id name color }
    attachments(first: 25) { nodes { url } }
    team { states(first: 100) { nodes { id name type color position } } }
    """

    private func fetch(_ identifier: String) {
        guard reads[identifier] == nil, !writes.contains(identifier), let apiKey else { return }
        let token = UUID()
        reads[identifier] = token

        Task {
            let query = "query($id: String!) { issue(id: $id) { \(Self.issueFields) } }"
            let data = await request(query, variables: ["id": identifier], key: apiKey)
            guard reads[identifier] == token else { return }

            reads.removeValue(forKey: identifier)
            let issue = Self.parse(data?["issue"]) ?? cache[identifier]?.issue
            cache[identifier] = CacheEntry(issue: issue, date: Date())
            onUpdate?()
        }
    }

    private func request(_ query: String, variables: [String: String], key: String) async -> [String: Any]? {
        guard let endpoint = URL(string: "https://api.linear.app/graphql") else { return nil }
        var request = URLRequest(url: endpoint, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["errors"] == nil else { return nil }
        return root["data"] as? [String: Any]
    }

    private static func parse(_ value: Any?) -> LinearIssue? {
        guard let value,
              let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed),
              let payload = try? JSONDecoder().decode(IssuePayload.self, from: data) else { return nil }

        return LinearIssue(
            id: payload.id,
            identifier: payload.identifier,
            title: payload.title,
            url: payload.url,
            status: payload.state,
            workflow: payload.team.states.nodes,
            project: payload.project,
            pullRequests: payload.attachments.nodes.map(\.url).filter(PullRequestStatus.isGitHubURL))
    }

    private struct IssuePayload: Decodable {
        struct Connection<Node: Decodable>: Decodable {
            let nodes: [Node]
        }

        struct Team: Decodable {
            let states: Connection<LinearIssue.Status>
        }

        struct Attachment: Decodable {
            let url: URL
        }

        let id: String
        let identifier: String
        let title: String
        let url: URL?
        let state: LinearIssue.Status
        let team: Team
        let project: LinearIssue.Project?
        let attachments: Connection<Attachment>
    }
}

extension Color {
    /// Parses `#RRGGBB` colors as returned by the Linear API.
    init?(linearHex: String?) {
        guard let linearHex else { return nil }
        let hex = linearHex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard hex.count == 6, let value = Int(hex, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255)
    }
}
