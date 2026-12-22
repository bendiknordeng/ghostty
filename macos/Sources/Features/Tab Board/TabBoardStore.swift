import AppKit
import Combine
import Darwin
import UserNotifications

/// A coding agent running in a tab.
enum TabAgent: Equatable {
    case claude
    case codex
    case antigravity

    var name: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }
}

/// Everything the board shows about a single tab.
struct TabInfo: Equatable, Identifiable {
    let id: ObjectIdentifier
    var title: String
    var pwd: String?
    var repoName: String?
    var branch: String?
    var agent: TabAgent?
    var isWorking: Bool
    var needsAttention: Bool
    var issueKey: String?
    var issue: LinearIssue?
    var isAwaitingBoardColumn = false
    var isMovingIssue: Bool
    var pullRequest: PullRequestStatus?
    var deployment: WebDeployment?
    var localURLs: [URL] = []
    var tmux: TabTmuxInfo?
    var isAgentHubMenu = false
    var modelLabel: String?
    var subagents: [TabSubagentInfo] = []

    /// The linked git worktree the tab works in, by folder name.
    var worktree: String?

    /// Lines added and removed compared with the default branch.
    var diff: GitDiffSummary?

    /// The pwd with the home directory shortened to `~`.
    var displayPwd: String? {
        guard let pwd else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if pwd == home { return "~" }
        if pwd.hasPrefix(home + "/") { return "~" + pwd.dropFirst(home.count) }
        return pwd
    }

    /// The title after a leading issue key (`edda work` names sessions "PRO-1234 Title"),
    /// or nil when the title does not start with the tab's issue key.
    var titleAfterIssueKey: String? {
        guard let key = issueKey, title.uppercased().hasPrefix(key) else { return nil }
        let rest = title.dropFirst(key.count).drop { " -–—:·".contains($0) }
        return rest.isEmpty ? nil : String(rest)
    }

    var linearURL: URL? {
        guard let issueKey else { return nil }
        var url = URLComponents()
        url.scheme = "linear"
        url.host = "linear.app"
        url.path = "/issue/\(issueKey)"
        return url.url
    }

    func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        let tmuxTag = tmux != nil ? "tmux" : nil
        let hubTag = (tmux?.isAgentHub == true || isAgentHubMenu) ? "agent hub" : nil
        let subagentTerms = subagents.flatMap { [$0.title, $0.modelLabel] }
        return ([
            title, pwd, branch, worktree, repoName, issueKey,
            issue?.title, issue?.project?.name, issue?.status.name, agent?.name,
            tmux?.sessionName, tmuxTag, hubTag, modelLabel,
        ] + subagentTerms)
            .compactMap { $0 }
            .contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

/// Tracks metadata and agent activity for every terminal tab in the app.
///
/// Tabs are polled twice a second, which is cheap (in-memory surface state, a cached
/// `.git` read and a `proc_pidpath` call per surface) and far more reliable than trying
/// to observe every source of change. The store also turns an agent finishing its turn
/// in a background tab into a notification and an "needs attention" badge.
@MainActor
final class TabBoardStore: ObservableObject {
    static let shared = TabBoardStore()

    @Published private(set) var tabs: [ObjectIdentifier: TabInfo] = [:]

    private struct AgentState {
        var firstSeenAt = Date()
        var workStartedAt: Date?
        var lastWorkingAt: Date?
        var wasWorking = false
        var wasSeen = false
        var needsAttention = false
    }

    private var agentStates: [ObjectIdentifier: AgentState] = [:]
    private var timer: Timer?

    private var activeWorktrees: [ObjectIdentifier: String] = [:]
    private var directProcessIDs: [ObjectIdentifier: [pid_t]] = [:]
    private var processIDs: [ObjectIdentifier: Set<pid_t>] = [:]
    private var lastProcessSample: Date?

    private let processInterval: TimeInterval = 2

    /// Claude Code briefly clears its progress report between tool calls, so a tab keeps
    /// counting as working for this long after the last progress report.
    private let workingGrace: TimeInterval = 3

    /// Turns shorter than this never notify, which filters out progress flickers.
    private let minimumTurnForNotification: TimeInterval = 3

    /// Tabs whose agent finished or asked for input while you were elsewhere. This feeds
    /// the Dock badge together with Ghostty's own bell count.
    private(set) var agentAttentionCount = 0

    private var didRequestNotificationAuthorization = false

    private init() {
        LinearClient.shared.onUpdate = { [weak self] in
            MainActor.assumeIsolated { self?.update() }
        }
        PullRequestClient.shared.onUpdate = { [weak self] in self?.update() }
        WebDeploymentClient.shared.onUpdate = { [weak self] in self?.update() }
        GitDiffStats.shared.onUpdate = { [weak self] in self?.update() }
        LocalServers.shared.onUpdate = { [weak self] in self?.update() }
        TmuxSessions.shared.onUpdate = { [weak self] in self?.update() }

        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Re-reads every tab right away instead of waiting for the next poll.
    func setNeedsUpdate() {
        update()
    }

    private func update() {
        let now = Date()
        let sampleProcesses = lastProcessSample.map { now.timeIntervalSince($0) >= processInterval } ?? true
        let showsLocalURLs = TabBoardModel.isVisible
        if sampleProcesses { lastProcessSample = now }

        var next: [ObjectIdentifier: TabInfo] = [:]
        var localScopes: [LocalServers.Scope] = []
        var allDirectPIDs: Set<pid_t> = []
        var hasAgents = false
        for window in NSApp.windows {
            guard let controller = window.windowController as? TerminalController else { continue }
            let id = ObjectIdentifier(window)
            if sampleProcesses || directProcessIDs[id] == nil {
                directProcessIDs[id] = Self.processes(in: controller)
            }
            let directPIDs = directProcessIDs[id] ?? []
            let directSet = Set(directPIDs)
            allDirectPIDs.formUnion(directSet)

            let tmuxClient = TmuxSessions.shared.client(for: directSet)
            let combinedPIDs = tmuxClient.map { directPIDs + $0.paneProcessIDs } ?? directPIDs
            let combinedSet = Set(combinedPIDs)
            if sampleProcesses || processIDs[id] != combinedSet {
                processIDs[id] = combinedSet
                activeWorktrees[id] = Self.activeWorktree(pids: combinedPIDs)
            }

            var (tabInfo, localScope) = info(
                for: window,
                controller: controller,
                directPIDs: directPIDs,
                tmuxClient: tmuxClient,
                now: now)
            if tabInfo.agent != nil { hasAgents = true }
            if showsLocalURLs {
                tabInfo.localURLs = LocalServers.shared.urls(in: localScope)
            }
            if showsLocalURLs || TmuxSessions.shared.claudeInBackground(pids: combinedPIDs) != nil {
                localScopes.append(localScope)
            }
            next[id] = tabInfo
        }

        TmuxSessions.shared.refresh(surfacePIDs: allDirectPIDs, hasAgents: hasAgents, now: now)
        LocalServers.shared.refresh(scopes: localScopes, now: now)

        agentStates = agentStates.filter { next[$0.key] != nil }
        activeWorktrees = activeWorktrees.filter { next[$0.key] != nil }
        directProcessIDs = directProcessIDs.filter { next[$0.key] != nil }
        processIDs = processIDs.filter { next[$0.key] != nil }
        if next != tabs {
            tabs = next
        }

        if !next.isEmpty {
            requestNotificationAuthorization()
        }

        let attentionCount = agentStates.values.filter(\.needsAttention).count
        if attentionCount != agentAttentionCount {
            agentAttentionCount = attentionCount
            (NSApp.delegate as? AppDelegate)?.syncDockBadge()
        }
    }

    /// Ghostty only asks for notification permission when a program sends a desktop
    /// notification escape sequence, which agents rarely do, so ask once up front.
    private func requestNotificationAuthorization() {
        guard !didRequestNotificationAuthorization else { return }
        didRequestNotificationAuthorization = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, error in
            if let error {
                Ghostty.logger.warning("tab board notification authorization failed: \(error, privacy: .public)")
            }
        }
    }

    /// Called when a program in a surface posts its own desktop notification, such as
    /// Claude Code asking for permission. Marks the tab as needing attention unless you
    /// are looking at it.
    func surfaceDidPostNotification(_ surface: Ghostty.SurfaceView) {
        guard let window = surface.window,
              window.windowController is TerminalController,
              !(NSApp.isActive && window.isKeyWindow) else { return }

        let id = ObjectIdentifier(window)
        var state = agentStates[id] ?? AgentState()
        state.needsAttention = true
        agentStates[id] = state
        update()
    }

    /// Claude Code reminds you that it is "waiting for your input" a while after a turn
    /// ends, even when it is only waiting for its own background command.
    func shouldSuppressNotification(from surface: Ghostty.SurfaceView, body: String) -> Bool {
        guard body.localizedCaseInsensitiveContains("waiting for your input"),
              let window = surface.window else { return false }
        return tabs[ObjectIdentifier(window)]?.isWorking == true
    }

    func setUnread(_ id: ObjectIdentifier, _ unread: Bool) {
        var state = agentStates[id] ?? AgentState()
        state.needsAttention = unread
        agentStates[id] = state
        update()
    }

    /// Posts a sample notification for the selected tab after a short delay, so you can
    /// switch away and check that notifications and the Dock badge work.
    func sendTestNotification() {
        guard let window = NSApp.keyWindow,
              let controller = window.windowController as? TerminalController,
              let surface = controller.focusedSurface,
              let info = tabs[ObjectIdentifier(window)] else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.notifyFinished(agent: info.agent ?? .claude, info: info, surface: surface)
                self.surfaceDidPostNotification(surface)
            }
        }
    }

    private func info(
        for window: NSWindow,
        controller: TerminalController,
        directPIDs: [pid_t],
        tmuxClient: TmuxClientSnapshot?,
        now: Date
    ) -> (TabInfo, LocalServers.Scope) {
        let id = ObjectIdentifier(window)
        let surfaces = Array(controller.surfaceTree)
        let focused = controller.focusedSurface ?? surfaces.first
        let rawTitle = window.title
        let isAgentHubMenu = tmuxClient == nil && TmuxSessions.isAgentHubMenu(pids: Set(directPIDs))

        let agent = tmuxClient?.agent
            ?? surfaces.lazy.compactMap(Self.agent(for:)).first
            ?? Self.agent(fromTitle: rawTitle)
        let directSession = (tmuxClient == nil)
            ? agent.flatMap { TmuxSessions.shared.directSessionMetadata(agent: $0, pids: directPIDs) }
            : nil

        let effectiveRawTitle: String
        if let tmuxTitle = tmuxClient?.resolvedTitle {
            effectiveRawTitle = tmuxTitle
        } else if isAgentHubMenu {
            effectiveRawTitle = "Agent Hub"
        } else if let directTitle = directSession?.title {
            effectiveRawTitle = directTitle
        } else {
            effectiveRawTitle = rawTitle
        }

        // Agents often work in a linked worktree while the shell stays in the main
        // checkout, so prefer the worktree their processes run in, then one named after
        // the tab's issue.
        let reportedPwd = tmuxClient?.panePath ?? focused?.pwd
        let shellPwd = reportedPwd ?? focused?.initialWorkingDirectory
        let shellGit = shellPwd.flatMap(GitInfo.lookup)
        let workRoot: String?
        if shellGit?.isLinkedWorktree == true {
            workRoot = nil
        } else {
            let shellIssueKey = LinearClient.identifier(in: [effectiveRawTitle, tmuxClient?.paneTitle, shellGit?.branch, shellPwd])
            workRoot = activeWorktrees[id] ?? Self.worktree(matching: shellIssueKey, in: shellGit)
        }
        let pwd = workRoot ?? shellPwd
        let git = workRoot.flatMap(GitInfo.lookup) ?? shellGit

        let reportsProgress = surfaces.contains { surface in
            guard let report = surface.progressReport else { return false }
            return report.state != .remove
        }
        let hasSpinner = Self.isSpinner(rawTitle.first)
            || Self.isSpinner(tmuxClient?.paneTitle.first)
        let runsInBackground = agent == .claude
            && TmuxSessions.shared.claudeInBackground(pids: tmuxClient?.paneProcessIDs ?? directPIDs).map {
                TmuxSessions.hasPendingCommand(claudePID: $0, serverPIDs: LocalServers.shared.serverPIDs)
            } == true
        let sessionWorking = (tmuxClient?.isWorking == true) || (directSession?.isWorking == true)
            || runsInBackground

        var state = agentStates[id] ?? AgentState(firstSeenAt: now)
        if agent != nil && (reportsProgress || hasSpinner || sessionWorking) {
            if state.workStartedAt == nil {
                state.workStartedAt = now
            }
            state.lastWorkingAt = now
        }

        let isWorking = state.lastWorkingAt.map { now.timeIntervalSince($0) < workingGrace } ?? false
        let isSeen = NSApp.isActive && window.isKeyWindow
        let issueKey = LinearClient.identifier(in: [git?.branch, effectiveRawTitle, tmuxClient?.paneTitle, pwd])
        let issue = issueKey.flatMap { LinearClient.shared.issue($0) }
        let startupAge = now.timeIntervalSince(state.firstSeenAt)
        let wasPlaced = tabs[id].map { !$0.isAwaitingBoardColumn } ?? false
        let awaitingDirectory = issueKey == nil && reportedPwd == nil && startupAge < 1
        let awaitingLinear = issue == nil && issueKey.map { LinearClient.shared.isFetching($0) } == true && startupAge < 2
        let pullRequest = PullRequestClient.shared.status(links: issue?.pullRequests ?? [], git: git)
        let title = Self.displayTitle(effectiveRawTitle, pwd: pwd)

        var info = TabInfo(
            id: id,
            title: title,
            pwd: pwd,
            repoName: git?.repoName,
            branch: git?.branch,
            agent: agent,
            isWorking: isWorking,
            needsAttention: false,
            issueKey: issueKey,
            issue: issue,
            isAwaitingBoardColumn: !wasPlaced && (awaitingDirectory || awaitingLinear),
            isMovingIssue: issue.map { LinearClient.shared.isMoving($0.identifier) } ?? false,
            pullRequest: pullRequest,
            deployment: pullRequest.flatMap { WebDeploymentClient.shared.deployment(for: $0) },
            tmux: tmuxClient?.info,
            isAgentHubMenu: isAgentHubMenu,
            modelLabel: tmuxClient?.modelLabel ?? directSession?.modelLabel,
            subagents: tmuxClient?.subagents ?? directSession?.subagents ?? [],
            worktree: git?.isLinkedWorktree == true ? git?.worktreeName : nil,
            diff: git.flatMap { GitDiffStats.shared.summary(for: $0.root) })

        if state.wasWorking && !isWorking {
            let turnLength = state.workStartedAt.map { now.timeIntervalSince($0) } ?? 0
            if !isSeen && turnLength >= minimumTurnForNotification, let agent, let focused {
                state.needsAttention = true
                notifyFinished(agent: agent, info: info, surface: focused)
            }
            state.workStartedAt = nil
        }

        // Like Slack, a tab becomes read when you switch to it. Marking the tab you are
        // looking at as unread sticks until you leave it and come back.
        if isWorking || (isSeen && !state.wasSeen) {
            state.needsAttention = false
        }

        state.wasWorking = isWorking
        state.wasSeen = isSeen
        agentStates[id] = state

        // A ringing bell also counts as unread so ⌥⇧↑/↓ can jump to it.
        info.needsAttention = state.needsAttention || (controller.bell && !isSeen)
        let worktree = git?.isLinkedWorktree == true ? git?.root : nil
        return (info, LocalServers.Scope(processes: processIDs[id] ?? [], worktree: worktree))
    }

    private static func processes(in controller: TerminalController) -> [pid_t] {
        let roots = controller.surfaceTree.compactMap { surface -> pid_t? in
            guard let foreground = surface.surfaceModel?.foregroundPID else { return nil }
            return ProcessStats.rootPID(fromForeground: pid_t(foreground))
        }
        return ProcessStats.descendants(of: roots)
    }

    /// The linked worktree most of the tab's processes run in, if any.
    private static func activeWorktree(pids: [pid_t]) -> String? {
        var counts: [String: Int] = [:]
        for pid in pids {
            guard let cwd = ProcessStats.cwd(pid),
                  let git = GitInfo.lookup(cwd),
                  git.isLinkedWorktree else { continue }
            counts[git.root, default: 0] += 1
        }

        return counts.max { $0.value < $1.value }?.key
    }

    /// A linked worktree of the repository whose folder or branch names the issue.
    private static func worktree(matching issueKey: String?, in git: GitInfo.Result?) -> String? {
        guard let issueKey, let git else { return nil }
        let key = issueKey.lowercased()
        return GitInfo.worktrees(commonGitDir: git.commonGitDir).first { path in
            URL(fileURLWithPath: path).lastPathComponent.lowercased().contains(key)
                || (GitInfo.lookup(path)?.branch?.lowercased().contains(key) ?? false)
        }
    }

    private func notifyFinished(agent: TabAgent, info: TabInfo, surface: Ghostty.SurfaceView) {
        let issue = info.issue.map { "\($0.identifier) \($0.title)" } ?? info.issueKey
        let body = [issue, info.repoName, info.branch]
            .compactMap { $0 }
            .joined(separator: " · ")

        // We only notify for tabs you are not looking at, so don't let Ghostty suppress
        // the banner based on surface focus.
        surface.showUserNotification(
            title: "\(agent.name) is ready for you",
            body: body.isEmpty ? (info.displayPwd ?? info.title) : body,
            requireFocus: false)

        if !NSApp.isActive {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    // MARK: Detection

    /// Agents are often started through wrappers (shell functions, proxies, node or python
    /// launchers), so the foreground process is not necessarily the agent itself. Search
    /// the foreground process and a few levels of its descendants.
    private static func agent(for surface: Ghostty.SurfaceView) -> TabAgent? {
        guard let foreground = surface.surfaceModel?.foregroundPID else { return nil }

        var queue: [(pid: pid_t, depth: Int)] = [(pid_t(foreground), 0)]
        while !queue.isEmpty {
            let (pid, depth) = queue.removeFirst()
            if let agent = agent(forPID: pid) {
                return agent
            }

            if depth < 4 {
                queue.append(contentsOf: ProcessStats.childPIDs(of: pid).map { ($0, depth + 1) })
            }
        }

        return nil
    }

    nonisolated static func agent(forPID pid: pid_t) -> TabAgent? {
        // Claude Code installs versioned binaries such as ~/.local/share/claude/versions/2.1.0,
        // so the process name alone is just a version number.
        guard let path = ProcessStats.path(pid)?.lowercased() else {
            switch ProcessStats.commandName(pid)?.lowercased() {
            case "claude": return .claude
            case "codex": return .codex
            case "agy": return .antigravity
            default: return nil
            }
        }
        if path.contains("/claude/versions/") || path.hasSuffix("/claude") {
            return .claude
        }

        if path.hasSuffix("/codex") || path.contains("/codex/") {
            return .codex
        }

        if path.hasSuffix("/agy") || path.contains("/antigravity-cli/") {
            return .antigravity
        }

        return nil
    }

    /// Claude Code prefixes the terminal title with ✳ while it is running.
    private static func agent(fromTitle title: String) -> TabAgent? {
        title.hasPrefix("✳") ? .claude : nil
    }

    /// Spinner glyphs that agents put at the start of the title while busy.
    private static func isSpinner(_ character: Character?) -> Bool {
        guard let scalar = character?.unicodeScalars.first else { return false }
        if (0x2800...0x28FF).contains(scalar.value) { return true }
        return "◐◓◑◒".unicodeScalars.contains(scalar)
    }

    /// Drops agent status glyphs from the title and replaces the default
    /// `user@host:path` shell title with the directory name.
    private static func displayTitle(_ title: String, pwd: String?) -> String {
        var result = Substring(title)
        while let first = result.first,
              !first.isLetter, !first.isNumber, !"~/.([".contains(first),
              result.dropFirst().first == " " {
            result = result.dropFirst(2)
        }

        let trimmed = result.trimmingCharacters(in: .whitespaces)
        if let pwd, trimmed.contains("@"), trimmed.contains(":"), !trimmed.contains(" ") {
            return URL(fileURLWithPath: pwd).lastPathComponent
        }

        if !trimmed.isEmpty && trimmed != "👻" { return trimmed }
        if let pwd { return URL(fileURLWithPath: pwd).lastPathComponent }
        return "Terminal"
    }
}
