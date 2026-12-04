import Foundation

struct WebDeployment: Equatable {
    enum State: Equatable {
        case queued
        case deploying(since: Date)
        case deployed(at: Date)
        case failed
    }

    let state: State
    let url: URL?
}

@MainActor
final class WebDeploymentClient {
    static let shared = WebDeploymentClient()

    private nonisolated static let repository = "Edda-AI/edda-core"
    private nonisolated static let workflow = "web-prod-release.yml"
    private nonisolated static let organization = "8g9s5l27lp"

    private struct Match {
        let candidates: [Candidate]
        let deployment: WebDeployment?
        let checkedAt: Date
    }

    private struct Candidate: Equatable {
        let sha: String
        let deployment: WebDeployment
    }

    private struct Workflow: Decodable {
        struct Jobs: Decodable {
            let finished: Int
        }

        let workflowId: String
        let runId: String
        let status: String
        let workflowPath: String
        let headSha: String
        let sha: String
        let jobCounts: Jobs

        var isActive: Bool { status == "queued" || status == "running" }

        var lookupKey: String { "\(workflowId):\(status)" }

        var url: URL? {
            URL(string: "https://depot.dev/orgs/\(WebDeploymentClient.organization)/workflows/\(workflowId)")
        }
    }

    private struct Detail: Decodable {
        struct Job: Decodable {
            let jobKey: String
            let startedAt: String?
        }

        let jobs: [Job]
    }

    private struct LogEvent: Decodable {
        let stepName: String?
        let body: String?
        let timestamp: String?
    }

    private let queue = DispatchQueue(label: "com.mitchellh.ghostty.web-deployment", qos: .utility)
    private var candidates: [Candidate] = []
    private var terminalRuns: [String: Candidate] = [:]
    private var lastRefresh = Date.distantPast
    private var refreshing = false
    private var comparisons: [String: Match] = [:]
    private var comparing: Set<String> = []
    var onUpdate: (() -> Void)?

    func deployment(for pull: PullRequestStatus) -> WebDeployment? {
        guard pull.state == "MERGED", PullRequestStatus.isGitHubURL(pull.url),
              pull.url.pathComponents[1...2].joined(separator: "/").lowercased() == Self.repository.lowercased(),
              let sha = pull.mergeCommit?.oid, Self.isCommit(sha) else { return nil }

        if !refreshing && Date().timeIntervalSince(lastRefresh) >= 30 {
            refresh()
        }

        let match = comparisons[sha]
        let candidatesChanged = match?.candidates != candidates
        let retry = match.map { $0.deployment == nil && Date().timeIntervalSince($0.checkedAt) >= 60 } ?? false
        if !candidates.isEmpty, candidatesChanged || retry, comparing.insert(sha).inserted {
            let current = candidates
            queue.async {
                let deployment = current.first { Self.contains(sha, in: $0.sha) }?.deployment
                DispatchQueue.main.async {
                    self.comparing.remove(sha)
                    guard current == self.candidates else { return }
                    self.comparisons[sha] = Match(candidates: current, deployment: deployment, checkedAt: Date())
                    if deployment != match?.deployment { self.onUpdate?() }
                }
            }
        }

        guard let deployment = match?.deployment else { return nil }
        if case .deployed = deployment.state { return deployment }
        return candidates.contains(where: { $0.deployment == deployment }) ? deployment : nil
    }

    private func refresh() {
        refreshing = true
        let cached = terminalRuns
        queue.async {
            let updated = Self.fetch(cached: cached)
            DispatchQueue.main.async {
                self.refreshing = false
                self.lastRefresh = Date()
                guard let updated else { return }
                self.terminalRuns = updated.terminalRuns
                let lastPromotion = self.candidates.filter {
                    if case .deployed = $0.deployment.state { return true }
                    return false
                }
                let next = updated.candidates.isEmpty ? lastPromotion : updated.candidates
                if self.candidates != next {
                    self.candidates = next
                    self.onUpdate?()
                }
            }
        }
    }

    private nonisolated static func fetch(cached: [String: Candidate]) -> (
        candidates: [Candidate], terminalRuns: [String: Candidate]
    )? {
        let args = ["ci", "workflow", "list", "--org", organization, "--repo", repository,
                    "--name", "WEB ▸ Prod Release", "--output", "json", "-n", "20"]
        guard let data = TabBoardCommand.output("depot", args),
              let decoded = try? decoder().decode([Workflow].self, from: data) else { return nil }

        let rows = decoded.filter { URL(fileURLWithPath: $0.workflowPath).lastPathComponent == workflow }
        var terminalRuns: [String: Candidate] = [:]
        var promotions: [Candidate] = []
        var active: [Candidate] = []
        var failures: [Candidate] = []

        for row in rows {
            if !row.isActive && row.status != "failed" && row.jobCounts.finished == 0 { continue }
            if !row.isActive && !promotions.isEmpty { continue }

            guard let candidate = cached[row.lookupKey] ?? evidence(for: row) else { continue }
            if !row.isActive { terminalRuns[row.lookupKey] = candidate }

            switch candidate.deployment.state {
            case .deployed: promotions.append(candidate)
            case .deploying, .queued: active.append(candidate)
            case .failed:
                if failures.isEmpty && active.isEmpty { failures.append(candidate) }
            }
        }

        return (promotions + active + failures, terminalRuns)
    }

    private nonisolated static func evidence(for row: Workflow) -> Candidate? {
        if row.status == "queued" {
            let sha = row.headSha.isEmpty ? row.sha : row.headSha
            guard isCommit(sha) else { return nil }
            return Candidate(sha: sha, deployment: WebDeployment(state: .queued, url: row.url))
        }

        let args = ["ci", "logs", row.runId, "--job", "release", "--org", organization, "--output", "json"]
        guard let logs = TabBoardCommand.output("depot", args), let text = String(bytes: logs, encoding: .utf8) else {
            return nil
        }

        let decoder = decoder()
        var isCheckout = true
        var checkoutCommits: Set<String> = []
        var promotion: Date?
        for line in text.split(separator: "\n") {
            guard let log = try? decoder.decode(LogEvent.self, from: Data(line.utf8)) else { continue }
            if let step = log.stepName, !step.isEmpty { isCheckout = false }
            guard let body = log.body?.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }

            if isCheckout && isCommit(body) { checkoutCommits.insert(body) }
            if log.stepName == "Promote deployment to production domains",
               body.hasPrefix("Production domains now point at https://"),
               let timestamp = date(log.timestamp) {
                promotion = timestamp
            }
        }

        guard checkoutCommits.count == 1, let sha = checkoutCommits.first else { return nil }
        let state: WebDeployment.State
        if let promotion {
            state = .deployed(at: promotion)
        } else if row.status == "running", let start = releaseStart(row.workflowId) {
            state = .deploying(since: start)
        } else if row.status == "failed" {
            state = .failed
        } else {
            return nil
        }

        return Candidate(sha: sha, deployment: WebDeployment(state: state, url: row.url))
    }

    private nonisolated static func releaseStart(_ id: String) -> Date? {
        let args = ["ci", "workflow", "show", id, "--org", organization, "--output", "json"]
        guard let data = TabBoardCommand.output("depot", args),
              let detail = try? decoder().decode(Detail.self, from: data) else { return nil }
        return date(detail.jobs.first { $0.jobKey == "\(workflow):release" }?.startedAt)
    }

    private nonisolated static func contains(_ merge: String, in deployed: String) -> Bool {
        if merge == deployed { return true }

        let endpoint = "repos/\(repository)/compare/\(merge)...\(deployed)?per_page=1"
        let args = ["api", endpoint, "--jq", ".status"]
        guard let data = TabBoardCommand.output("gh", args),
              let text = String(bytes: data, encoding: .utf8) else { return false }
        return text.trimmingCharacters(in: .whitespacesAndNewlines) == "ahead"
    }

    private nonisolated static func isCommit(_ value: String) -> Bool {
        value.count == 40 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private nonisolated static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    private nonisolated static func date(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions.remove(.withFractionalSeconds)
        return formatter.date(from: value)
    }
}
