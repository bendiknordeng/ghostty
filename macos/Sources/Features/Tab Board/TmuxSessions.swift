import Darwin
import Foundation
import SQLite3

struct TabTmuxInfo: Equatable {
    let sessionName: String
    let clientName: String
    let isAgentHub: Bool
    let windowCount: Int

    var hubURL: URL? {
        guard isAgentHub else { return nil }
        return URL(string: "http://127.0.0.1:4848")
    }
}

struct TabSubagentInfo: Equatable, Identifiable {
    let id: String
    let title: String
    let modelLabel: String?
    let isActive: Bool
    var agent: TabAgent? = nil
}

struct TmuxClientSnapshot: Equatable {
    let info: TabTmuxInfo
    let panePID: pid_t
    let panePath: String?
    let paneTitle: String
    let paneCommand: String
    let paneProcessIDs: [pid_t]
    let agent: TabAgent?
    let resolvedTitle: String?
    let isWorking: Bool
    let modelLabel: String?
    let subagents: [TabSubagentInfo]
}

struct AgentSessionMetadata: Equatable {
    let title: String?
    let isWorking: Bool
    let modelLabel: String?
    let subagents: [TabSubagentInfo]
}

@MainActor
final class TmuxSessions {
    static let shared = TmuxSessions()

    var onUpdate: (() -> Void)?

    private var clientsByPID: [pid_t: TmuxClientSnapshot] = [:]
    private var claudeSessionsByPID: [pid_t: ClaudeSessionEntry] = [:]
    private var agyConversations: [String: AgyConversationEntry] = [:]
    private var codexThreads: [String: String] = [:]
    private var hubMeta: [String: HubMetaEntry] = [:]
    private var hubThreadsByID: [String: HubThreadEntry] = [:]
    private var lastRefresh = Date.distantPast
    private var refreshing = false

    private let refreshInterval: TimeInterval = 2

    private struct HubThreadsResponse: Decodable {
        let threads: [HubThreadEntry]
    }

    private struct HubSubagentEntry: Decodable, Equatable {
        let id: String?
        let title: String?
        let status: String?
        let modelLabel: String?
        let provider: String?
    }

    private struct HubThreadEntry: Decodable, Equatable {
        let id: String?
        let tmuxName: String?
        let title: String?
        let status: String?
        let modelLabel: String?
        let children: [HubSubagentEntry]?

        var subagentInfos: [TabSubagentInfo] {
            (children ?? []).enumerated().compactMap { index, child in
                let trimmed = (child.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                let label = (child.modelLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let agent: TabAgent? = switch child.provider {
                case "claude": .claude
                case "codex": .codex
                case "agy": .antigravity
                default: nil
                }
                return TabSubagentInfo(
                    id: child.id ?? "\(trimmed)-\(index)",
                    title: trimmed,
                    modelLabel: label.isEmpty ? nil : label,
                    isActive: child.status == "active",
                    agent: agent)
            }
        }
    }

    private struct HubMetaEntry: Decodable, Equatable {
        let provider: String?
        let sessionId: String?
        let cwd: String?
        let title: String?
    }

    private struct ClaudeSessionEntry: Decodable, Equatable {
        let pid: pid_t?
        let sessionId: String?
        let name: String?
        let status: String?

        /// Claude Code keeps a static title glyph inside tmux, so its own session
        /// status is the only reliable sign that a turn is running.
        var isWorking: Bool { status == "busy" }

        /// The turn ended, but a background command is still running and Claude continues
        /// when it finishes.
        var isInBackground: Bool { status == "shell" }
    }

    private struct AgyConversationEntry: Equatable {
        let id: String
        let title: String
        let isWorking: Bool
    }

    private struct CodexIndexEntry: Decodable {
        let id: String
        let thread_name: String?
    }

    private struct SessionCaches {
        let hubMeta: [String: HubMetaEntry]
        let hubThreadsByTmux: [String: HubThreadEntry]
        let hubThreadsByID: [String: HubThreadEntry]
        let claudeSessions: [pid_t: ClaudeSessionEntry]
        let agyConversations: [String: AgyConversationEntry]
        let codexThreads: [String: String]
    }

    private struct Snapshot: Equatable {
        let clientsByPID: [pid_t: TmuxClientSnapshot]
        let claudeSessionsByPID: [pid_t: ClaudeSessionEntry]
        let agyConversations: [String: AgyConversationEntry]
        let codexThreads: [String: String]
        let hubMeta: [String: HubMetaEntry]
        let hubThreadsByID: [String: HubThreadEntry]
    }

    func client(for pids: Set<pid_t>) -> TmuxClientSnapshot? {
        for pid in pids {
            if let match = clientsByPID[pid] {
                return match
            }
        }
        return nil
    }

    /// The Claude process in `pids` that waits for a background command, if any.
    func claudeInBackground(pids: [pid_t]) -> pid_t? {
        pids.first { claudeSessionsByPID[$0]?.isInBackground == true }
    }

    /// Whether a background command of this Claude process will finish by itself. A web
    /// server started in the background never does, so it doesn't count as work.
    static func hasPendingCommand(claudePID: pid_t, serverPIDs: Set<pid_t>) -> Bool {
        let commands = ProcessStats.childPIDs(of: claudePID).filter { pid in
            ProcessStats.arguments(of: pid).contains { $0.contains("/.claude/shell-snapshots/") }
        }
        // Without a recognizable command, trust the status Claude reports.
        guard !commands.isEmpty else { return true }
        return commands.contains { serverPIDs.isDisjoint(with: ProcessStats.descendants(of: [$0])) }
    }

    func directSessionMetadata(agent: TabAgent, pids: [pid_t]) -> AgentSessionMetadata? {
        switch agent {
        case .claude:
            for pid in pids {
                guard let entry = claudeSessionsByPID[pid] else { continue }
                let hub = entry.sessionId.flatMap { Self.lookup(hubThreadsByID, id: $0) }
                let name = entry.name.flatMap { $0.isEmpty ? nil : $0 } ?? hub?.title
                let model = hub?.modelLabel.flatMap { $0.isEmpty ? nil : $0 }
                let subs = hub?.subagentInfos ?? []
                if name != nil || model != nil || !subs.isEmpty || entry.isWorking {
                    return AgentSessionMetadata(
                        title: name, isWorking: entry.isWorking, modelLabel: model, subagents: subs)
                }
            }
            return nil

        case .antigravity:
            for pid in pids {
                guard let id = Self.sessionID(from: ProcessStats.arguments(of: pid), flags: ["--conversation", "--resume", "-r"]) else {
                    continue
                }
                let entry = Self.lookup(agyConversations, id: id)
                let hub = Self.lookup(hubThreadsByID, id: id)
                if entry != nil || hub != nil {
                    let title = entry.flatMap { $0.title.isEmpty ? nil : $0.title } ?? hub?.title
                    let model = hub?.modelLabel.flatMap { $0.isEmpty ? nil : $0 }
                    return AgentSessionMetadata(
                        title: title,
                        isWorking: entry?.isWorking ?? false,
                        modelLabel: model,
                        subagents: hub?.subagentInfos ?? [])
                }
            }
            return nil

        case .codex:
            for pid in pids {
                guard let id = Self.codexSessionID(from: ProcessStats.arguments(of: pid)) else { continue }
                let threadTitle = Self.lookup(codexThreads, id: id).flatMap { $0.isEmpty ? nil : $0 }
                let hub = Self.lookup(hubThreadsByID, id: id)
                if threadTitle != nil || hub != nil {
                    let model = hub?.modelLabel.flatMap { $0.isEmpty ? nil : $0 }
                    return AgentSessionMetadata(
                        title: threadTitle ?? hub?.title,
                        isWorking: false,
                        modelLabel: model,
                        subagents: hub?.subagentInfos ?? [])
                }
            }
            return nil
        }
    }

    func refresh(surfacePIDs: Set<pid_t>, hasAgents: Bool, now: Date) {
        guard !refreshing, now.timeIntervalSince(lastRefresh) >= refreshInterval else { return }
        let hasTmux = surfacePIDs.contains(where: Self.isTmuxPID)
        guard hasTmux || hasAgents || !clientsByPID.isEmpty else { return }

        refreshing = true
        Task {
            let snapshot = await Task.detached(priority: .utility) {
                Self.captureSnapshot(queryTmux: hasTmux)
            }.value

            let changed = snapshot.clientsByPID != clientsByPID
                || snapshot.claudeSessionsByPID != claudeSessionsByPID
                || snapshot.agyConversations != agyConversations
                || snapshot.codexThreads != codexThreads
                || snapshot.hubMeta != hubMeta
                || snapshot.hubThreadsByID != hubThreadsByID

            clientsByPID = snapshot.clientsByPID
            claudeSessionsByPID = snapshot.claudeSessionsByPID
            agyConversations = snapshot.agyConversations
            codexThreads = snapshot.codexThreads
            hubMeta = snapshot.hubMeta
            hubThreadsByID = snapshot.hubThreadsByID
            lastRefresh = Date()
            refreshing = false

            if changed {
                onUpdate?()
            }
        }
    }

    func detach(clientName: String) {
        Task.detached(priority: .utility) {
            _ = TabBoardCommand.output("tmux", ["detach-client", "-t", clientName], timeout: 3)
            await MainActor.run {
                TmuxSessions.shared.lastRefresh = Date.distantPast
                TmuxSessions.shared.onUpdate?()
            }
        }
    }

    nonisolated static func isAgentHubMenu(pids: Set<pid_t>) -> Bool {
        for pid in pids {
            guard let path = ProcessStats.path(pid)?.lowercased(),
                  path.hasSuffix("/node") else { continue }
            let args = ProcessStats.arguments(of: pid)
            if args.contains(where: { $0.hasSuffix("/agents.mjs") || $0.hasSuffix("/agent-tmux.mjs") }) {
                return true
            }
        }
        return false
    }

    private nonisolated static func isTmuxPID(_ pid: pid_t) -> Bool {
        if let path = ProcessStats.path(pid)?.lowercased() {
            return path.hasSuffix("/tmux")
        }
        return ProcessStats.commandName(pid)?.lowercased() == "tmux"
    }

    private nonisolated static func captureSnapshot(queryTmux: Bool) -> Snapshot {
        let hubThreads = loadHubThreads()
        var byTmux: [String: HubThreadEntry] = [:]
        var byID: [String: HubThreadEntry] = [:]
        for thread in hubThreads {
            if let tmux = thread.tmuxName?.lowercased(), !tmux.isEmpty {
                byTmux[tmux] = thread
            }
            if let id = thread.id?.lowercased(), !id.isEmpty {
                byID[id] = thread
                if id.count >= 6 {
                    let prefix = String(id.prefix(6))
                    if byID[prefix] == nil { byID[prefix] = thread }
                }
            }
        }
        let caches = SessionCaches(
            hubMeta: loadHubMeta(),
            hubThreadsByTmux: byTmux,
            hubThreadsByID: byID,
            claudeSessions: loadClaudeSessions(),
            agyConversations: loadAgyConversations(),
            codexThreads: loadCodexThreads())
        let clients = queryTmux ? loadTmuxClients(caches: caches) : [:]

        return Snapshot(
            clientsByPID: clients,
            claudeSessionsByPID: caches.claudeSessions,
            agyConversations: caches.agyConversations,
            codexThreads: caches.codexThreads,
            hubMeta: caches.hubMeta,
            hubThreadsByID: byID)
    }

    private nonisolated static func loadTmuxClients(caches: SessionCaches) -> [pid_t: TmuxClientSnapshot] {
        let format = "#{client_pid}\t#{client_name}\t#{session_name}\t#{pane_pid}\t#{pane_current_path}\t#{pane_title}\t#{pane_current_command}\t#{session_windows}"
        guard let output = TabBoardCommand.output("tmux", ["list-clients", "-F", format], timeout: 3),
              let text = String(bytes: output, encoding: .utf8) else { return [:] }

        var result: [pid_t: TmuxClientSnapshot] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let fields = rawLine.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 8,
                  let clientPID = pid_t(fields[0]),
                  let panePID = pid_t(fields[3]) else { continue }

            let clientName = fields[1]
            let sessionName = fields[2]
            let panePath = fields[4].isEmpty ? nil : fields[4]
            let paneTitle = fields[5]
            let paneCommand = fields[6]
            let windowCount = max(1, Int(fields[7]) ?? 1)

            let paneProcessIDs = ProcessStats.descendants(of: [panePID], limit: 256)
            let meta = caches.hubMeta[sessionName]
            let sessionPrefixAgent = agent(fromSessionName: sessionName)
            let isAgentHub = meta != nil || sessionPrefixAgent != nil

            let detectedAgent = detectAgent(
                paneProcessIDs: paneProcessIDs,
                paneCommand: paneCommand,
                paneTitle: paneTitle,
                metaProvider: meta?.provider,
                sessionPrefixAgent: sessionPrefixAgent)

            let context = PaneContext(
                agent: detectedAgent,
                sessionName: sessionName,
                paneTitle: paneTitle,
                paneCommand: paneCommand,
                paneProcessIDs: paneProcessIDs,
                meta: meta)
            let resolved = resolveTitleAndWorking(context: context, caches: caches)

            let info = TabTmuxInfo(
                sessionName: sessionName,
                clientName: clientName,
                isAgentHub: isAgentHub,
                windowCount: windowCount)

            result[clientPID] = TmuxClientSnapshot(
                info: info,
                panePID: panePID,
                panePath: panePath,
                paneTitle: paneTitle,
                paneCommand: paneCommand,
                paneProcessIDs: paneProcessIDs,
                agent: detectedAgent,
                resolvedTitle: resolved.title,
                isWorking: resolved.isWorking,
                modelLabel: resolved.modelLabel,
                subagents: resolved.subagents)
        }
        return result
    }

    private struct PaneContext {
        let agent: TabAgent?
        let sessionName: String
        let paneTitle: String
        let paneCommand: String
        let paneProcessIDs: [pid_t]
        let meta: HubMetaEntry?
    }

    private nonisolated static func detectAgent(
        paneProcessIDs: [pid_t],
        paneCommand: String,
        paneTitle: String,
        metaProvider: String?,
        sessionPrefixAgent: TabAgent?
    ) -> TabAgent? {
        for pid in paneProcessIDs {
            if let agent = TabBoardStore.agent(forPID: pid) {
                return agent
            }
        }

        switch paneCommand.lowercased() {
        case "claude": return .claude
        case "codex": return .codex
        case "agy": return .antigravity
        default: break
        }

        if paneTitle.hasPrefix("✳") {
            return .claude
        }

        if let provider = metaProvider?.lowercased() {
            switch provider {
            case "claude": return .claude
            case "codex": return .codex
            case "agy", "antigravity": return .antigravity
            default: break
            }
        }

        return sessionPrefixAgent
    }

    private nonisolated static func resolveTitleAndWorking(
        context: PaneContext,
        caches: SessionCaches
    ) -> (title: String?, isWorking: Bool, modelLabel: String?, subagents: [TabSubagentInfo]) {
        let cleanPaneTitle = sanitizePaneTitle(context.paneTitle, paneCommand: context.paneCommand)
        let metaTitle = context.meta?.title.flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != context.sessionName else { return nil }
            return trimmed
        }

        let hubByTmux = caches.hubThreadsByTmux[context.sessionName.lowercased()]
        func resolveHub(sessionID: String?) -> HubThreadEntry? {
            if let hubByTmux { return hubByTmux }
            return sessionID.flatMap { lookup(caches.hubThreadsByID, id: $0) }
        }
        func cleanHubTitle(_ hub: HubThreadEntry?) -> String? {
            guard let raw = hub?.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  raw != context.sessionName else { return nil }
            return raw
        }
        func cleanModel(_ hub: HubThreadEntry?) -> String? {
            guard let raw = hub?.modelLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return raw
        }

        switch context.agent {
        case .claude:
            let claudeEntry = context.paneProcessIDs.compactMap { caches.claudeSessions[$0] }.first
            let claudeName = claudeEntry?.name.flatMap { $0.isEmpty ? nil : $0 }
            let sessionID = claudeEntry?.sessionId ?? context.meta?.sessionId ?? sessionSuffix(from: context.sessionName, prefix: "claude-")
            let hub = resolveHub(sessionID: sessionID)
            return (
                cleanPaneTitle ?? claudeName ?? cleanHubTitle(hub) ?? metaTitle ?? context.sessionName,
                claudeEntry?.isWorking ?? false,
                cleanModel(hub),
                hub?.subagentInfos ?? []
            )

        case .antigravity:
            let argID = context.paneProcessIDs.lazy.compactMap {
                sessionID(from: ProcessStats.arguments(of: $0), flags: ["--conversation", "--resume", "-r"])
            }.first
            let sessionID = argID ?? context.meta?.sessionId ?? sessionSuffix(from: context.sessionName, prefix: "agy-")
            let entry = sessionID.flatMap { lookup(caches.agyConversations, id: $0) }
            let dbTitle = entry.flatMap { $0.title.isEmpty ? nil : $0.title }
            let hub = resolveHub(sessionID: sessionID)
            return (
                dbTitle ?? cleanHubTitle(hub) ?? cleanPaneTitle ?? metaTitle ?? context.sessionName,
                entry?.isWorking ?? false,
                cleanModel(hub),
                hub?.subagentInfos ?? []
            )

        case .codex:
            let argID = context.paneProcessIDs.lazy.compactMap {
                codexSessionID(from: ProcessStats.arguments(of: $0))
            }.first
            let sessionID = argID ?? context.meta?.sessionId ?? sessionSuffix(from: context.sessionName, prefix: "codex-")
            let threadTitle = sessionID.flatMap { lookup(caches.codexThreads, id: $0) }.flatMap { $0.isEmpty ? nil : $0 }
            let hub = resolveHub(sessionID: sessionID)
            return (
                threadTitle ?? cleanHubTitle(hub) ?? cleanPaneTitle ?? metaTitle ?? context.sessionName,
                false,
                cleanModel(hub),
                hub?.subagentInfos ?? []
            )

        case nil:
            let hub = hubByTmux
            return (
                cleanPaneTitle ?? cleanHubTitle(hub) ?? metaTitle ?? context.sessionName,
                false,
                cleanModel(hub),
                hub?.subagentInfos ?? []
            )
        }
    }

    private nonisolated static func sanitizePaneTitle(_ title: String, paneCommand: String) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let host = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let shortHost = host.split(separator: ".").first.map(String.init) ?? host
        if trimmed.caseInsensitiveCompare(host) == .orderedSame
            || trimmed.caseInsensitiveCompare(shortHost) == .orderedSame
            || trimmed.caseInsensitiveCompare(ProcessInfo.processInfo.hostName) == .orderedSame {
            return nil
        }

        if trimmed.hasPrefix("/") {
            return nil
        }

        let lower = trimmed.lowercased()
        let genericNames: Set<String> = ["zsh", "bash", "fish", "sh", "node", "claude", "codex", "agy", "tmux"]
        if genericNames.contains(lower) || lower == paneCommand.lowercased() {
            return nil
        }

        return trimmed
    }

    private nonisolated static func agent(fromSessionName name: String) -> TabAgent? {
        let lower = name.lowercased()
        if lower.hasPrefix("claude-") { return .claude }
        if lower.hasPrefix("codex-") { return .codex }
        if lower.hasPrefix("agy-") { return .antigravity }
        return nil
    }

    private nonisolated static func sessionSuffix(from sessionName: String, prefix: String) -> String? {
        let lower = sessionName.lowercased()
        guard lower.hasPrefix(prefix) else { return nil }
        let suffix = String(lower.dropFirst(prefix.count))
        return suffix.count >= 4 ? suffix : nil
    }

    private nonisolated static func sessionID(from args: [String], flags: [String]) -> String? {
        guard args.count > 1 else { return nil }
        for index in 1..<args.count {
            let arg = args[index]
            for flag in flags {
                if arg == flag, index + 1 < args.count {
                    let next = args[index + 1]
                    if !next.isEmpty, !next.hasPrefix("-") { return next }
                }
                if arg.hasPrefix(flag + "=") {
                    let value = String(arg.dropFirst(flag.count + 1))
                    if !value.isEmpty { return value }
                }
            }
        }
        return nil
    }

    private nonisolated static func codexSessionID(from args: [String]) -> String? {
        guard let resumeIndex = args.firstIndex(of: "resume") else { return nil }
        for arg in args.dropFirst(resumeIndex + 1) {
            if !arg.hasPrefix("-"), arg.count >= 6 {
                return arg
            }
        }
        return nil
    }

    private nonisolated static func lookup<T>(_ map: [String: T], id: String) -> T? {
        let lower = id.lowercased()
        if let exact = map[lower] { return exact }
        if lower.count >= 6, let prefixed = map[String(lower.prefix(6))] { return prefixed }
        return nil
    }

    private nonisolated static func loadHubThreads() -> [HubThreadEntry] {
        let tokenURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/mobile-hub/.token")
        guard let rawToken = try? String(contentsOf: tokenURL, encoding: .utf8) else { return [] }
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, let url = URL(string: "http://127.0.0.1:4848/api/threads") else { return [] }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1.5)
        request.setValue("hub_token=\(token)", forHTTPHeaderField: "Cookie")

        let semaphore = DispatchSemaphore(value: 0)
        var payload: Data?
        let task = URLSession.shared.dataTask(with: request) { data, response, _ in
            if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                payload = data
            }
            semaphore.signal()
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + 1.5)

        guard let data = payload,
              let decoded = try? JSONDecoder().decode(HubThreadsResponse.self, from: data) else {
            return []
        }
        return decoded.threads
    }

    private nonisolated static func loadHubMeta() -> [String: HubMetaEntry] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/mobile-hub/session-meta.json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: HubMetaEntry].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private nonisolated static func loadClaudeSessions() -> [pid_t: ClaudeSessionEntry] {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/sessions")
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return [:]
        }

        var result: [pid_t: ClaudeSessionEntry] = [:]
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let entry = try? JSONDecoder().decode(ClaudeSessionEntry.self, from: data),
                  let pid = entry.pid else { continue }
            result[pid] = entry
        }
        return result
    }

    private nonisolated static func loadCodexThreads() -> [String: String] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/session_index.jsonl")
        guard let data = try? Data(contentsOf: url),
              let text = String(bytes: data, encoding: .utf8) else { return [:] }

        let decoder = JSONDecoder()
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let entry = try? decoder.decode(CodexIndexEntry.self, from: Data(line.utf8)),
                  let name = entry.thread_name?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { continue }
            let key = entry.id.lowercased()
            result[key] = name
            if key.count >= 6 {
                result[String(key.prefix(6))] = name
            }
        }
        return result
    }

    private nonisolated static func loadAgyConversations() -> [String: AgyConversationEntry] {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/conversation_summaries.db").path
        guard FileManager.default.fileExists(atPath: path) else { return [:] }

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return [:]
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)

        let query = """
            SELECT conversation_id, title, status, not_fully_idle
            FROM conversation_summaries
            ORDER BY last_modified_time DESC
            LIMIT 100
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            return [:]
        }
        defer { sqlite3_finalize(statement) }

        var result: [String: AgyConversationEntry] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let idC = sqlite3_column_text(statement, 0) else { continue }
            let id = String(cString: idC).lowercased()
            let title = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            let status = sqlite3_column_text(statement, 2).map { String(cString: $0) } ?? ""
            let notFullyIdle = sqlite3_column_int(statement, 3) != 0
            let isWorking = status == "CASCADE_RUN_STATUS_RUNNING" || notFullyIdle

            let entry = AgyConversationEntry(id: id, title: title, isWorking: isWorking)
            result[id] = entry
            if id.count >= 6 {
                let prefix = String(id.prefix(6))
                if result[prefix] == nil {
                    result[prefix] = entry
                }
            }
        }
        return result
    }
}
