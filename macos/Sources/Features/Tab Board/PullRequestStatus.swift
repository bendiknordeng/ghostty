import Foundation

struct PullRequestStatus: Decodable, Equatable {
    struct Check: Decodable, Equatable {
        let name: String?
        let context: String?
        let conclusion: String?
        let state: String?
        let status: String?
        let detailsUrl: URL?
        let targetUrl: URL?

        var title: String { name ?? context ?? "" }
        var url: URL? { detailsUrl ?? targetUrl }

        var failed: Bool {
            ["FAILURE", "ERROR", "TIMED_OUT", "STARTUP_FAILURE", "ACTION_REQUIRED"].contains(conclusion ?? state ?? "")
        }

        var pending: Bool {
            if let status { return status != "COMPLETED" }
            return state == "PENDING" || state == "EXPECTED"
        }
    }

    let number: Int
    let url: URL
    let state: String
    let isDraft: Bool
    let reviewDecision: String?
    let reviewRequests: [ReviewRequest]
    let statusCheckRollup: [Check]
    let headRefName: String
    let mergeCommit: Commit?
    var mergeQueueEntry: MergeQueueEntry?

    struct Commit: Decodable, Equatable {
        let oid: String
    }

    struct MergeQueueEntry: Decodable, Equatable {
        let position: Int
        let state: String
    }

    struct ReviewRequest: Decodable, Equatable {
        let login: String?
        let name: String?
        let slug: String?

        var displayName: String? { login ?? name ?? slug }
    }

    var reference: String { "#\(number)" }

    var statusLabel: String {
        if state == "MERGED" { return "Merged" }
        if state == "CLOSED" { return "Closed" }
        if isDraft { return "Draft" }
        if let entry = mergeQueueEntry {
            return entry.position > 0 ? "Merge queue · \(entry.position)" : "Merge queue"
        }

        switch reviewDecision {
        case "APPROVED": return "Approved"
        case "CHANGES_REQUESTED": return "Changes requested"
        case "REVIEW_REQUIRED": return "Waiting for review"
        default:
            return reviewRequests.isEmpty ? "Open" : "Waiting for review"
        }
    }

    var reviewers: [String] {
        reviewRequests.compactMap(\.displayName)
    }

    var failedChecks: [Check] { statusCheckRollup.filter(\.failed) }
    var failedLint: Bool { failedChecks.contains { $0.title.localizedCaseInsensitiveContains("lint") } }
    var checksPending: Bool {
        mergeQueueEntry?.state == "AWAITING_CHECKS" || statusCheckRollup.contains(where: \.pending)
    }

    static func isGitHubURL(_ url: URL) -> Bool {
        guard url.scheme == "https", url.host == "github.com",
              url.user == nil, url.password == nil, url.port == nil else { return false }
        let path = url.pathComponents
        return path.count == 5 && path[3] == "pull" && Int(path[4]) != nil
    }
}

@MainActor
final class PullRequestClient {
    static let shared = PullRequestClient()

    private struct Lookup: Hashable {
        let links: [URL]
        let root: String?
        let branch: String?
    }

    private struct Entry {
        let status: PullRequestStatus?
        let date: Date
    }

    private struct MergeQueueResponse: Decodable {
        struct Resource: Decodable {
            let mergeQueueEntry: PullRequestStatus.MergeQueueEntry?
        }

        struct Payload: Decodable {
            let resource: Resource?
        }

        let data: Payload
    }

    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 3
        queue.qualityOfService = .utility
        return queue
    }()

    private var cache: [Lookup: Entry] = [:]
    private var inFlight: Set<Lookup> = []
    var onUpdate: (() -> Void)?

    func status(links: [URL], git: GitInfo.Result?) -> PullRequestStatus? {
        let lookup = Lookup(links: links, root: git?.root, branch: git?.branch)
        guard !links.isEmpty || lookup.branch != nil else { return nil }

        let cached = cache[lookup]
        if !inFlight.contains(lookup), cached.map({ Date().timeIntervalSince($0.date) >= 45 }) ?? true {
            inFlight.insert(lookup)
            queue.addOperation {
                let status = Self.fetch(lookup)
                DispatchQueue.main.async {
                    self.inFlight.remove(lookup)
                    let previous = self.cache[lookup]?.status
                    self.cache[lookup] = Entry(status: status ?? previous, date: Date())
                    if let status, status != previous { self.onUpdate?() }
                }
            }
        }
        return cached?.status
    }

    private nonisolated static func fetch(_ lookup: Lookup) -> PullRequestStatus? {
        guard var status = findPullRequest(lookup) else { return nil }
        if status.state == "OPEN", !status.isDraft, PullRequestStatus.isGitHubURL(status.url) {
            status.mergeQueueEntry = mergeQueueEntry(for: status.url)
        }
        return status
    }

    private nonisolated static func findPullRequest(_ lookup: Lookup) -> PullRequestStatus? {
        let fields = "number,url,state,isDraft,reviewDecision,reviewRequests,statusCheckRollup,headRefName,mergeCommit"
        if let root = lookup.root, let branch = lookup.branch,
           let result = run(["pr", "view", "--json", fields], at: root), result.headRefName == branch {
            return result
        }

        var lastKnown: PullRequestStatus?
        for url in lookup.links {
            guard let result = run(["pr", "view", url.absoluteString, "--json", fields], at: nil) else { continue }
            if result.state == "OPEN" { return result }
            if lastKnown == nil || (lastKnown?.state == "CLOSED" && result.state == "MERGED") { lastKnown = result }
        }
        return lastKnown
    }

    private nonisolated static func mergeQueueEntry(for url: URL) -> PullRequestStatus.MergeQueueEntry? {
        let query = """
        query($url: URI!) {
            resource(url: $url) {
                ... on PullRequest { mergeQueueEntry { position state } }
            }
        }
        """
        let arguments = ["api", "graphql", "--hostname", "github.com", "-f", "query=\(query)", "-f", "url=\(url.absoluteString)"]
        guard let data = TabBoardCommand.output("gh", arguments, timeout: 5) else { return nil }
        return (try? JSONDecoder().decode(MergeQueueResponse.self, from: data))?.data.resource?.mergeQueueEntry
    }

    private nonisolated static func run(_ arguments: [String], at root: String?) -> PullRequestStatus? {
        guard let data = TabBoardCommand.output("gh", arguments, at: root) else { return nil }
        return try? JSONDecoder().decode(PullRequestStatus.self, from: data)
    }
}
