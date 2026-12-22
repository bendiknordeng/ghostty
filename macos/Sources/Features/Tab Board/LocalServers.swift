import Foundation

@MainActor
final class LocalServers {
    static let shared = LocalServers()

    struct Scope {
        let processes: Set<pid_t>
        let worktree: String?
    }

    private struct Listener: Hashable {
        let pid: pid_t
        let host: String
        let port: Int
    }

    private struct Socket {
        let listener: Listener
        let directory: String?
    }

    private struct Service {
        let pid: pid_t
        let worktree: String?
        let url: URL
    }

    private struct CacheEntry {
        let url: URL?
        let checkedAt: Date
    }

    private var services: [Service] = []

    /// Every live process seen serving a web page. Kept across scans, so one failed scan
    /// doesn't make a server look like an ordinary command.
    private(set) var serverPIDs: Set<pid_t> = []

    private var cache: [Listener: CacheEntry] = [:]
    private var lastScan = Date.distantPast
    private var scanning = false
    var onUpdate: (() -> Void)?

    func urls(in scope: Scope) -> [URL] {
        let startedHere = services.filter { scope.processes.contains($0.pid) }.map(\.url)
        let inWorktree = services.filter { $0.worktree != nil && $0.worktree == scope.worktree }.map(\.url)
        var seen: Set<URL> = []
        return (startedHere + inWorktree).filter { seen.insert($0).inserted }
    }

    func refresh(scopes: [Scope], now: Date) {
        guard !scopes.isEmpty, !scanning, now.timeIntervalSince(lastScan) >= 5 else { return }
        let processes = Set(scopes.flatMap(\.processes))
        let worktrees = Set(scopes.compactMap(\.worktree))
        guard !processes.isEmpty || !worktrees.isEmpty else { return }

        scanning = true
        Task {
            let sockets = await Task.detached(priority: .utility) { Self.readSockets() }.value
            var candidates: [Listener: String?] = [:]
            for socket in sockets {
                let worktree = socket.directory.flatMap { directory -> String? in
                    guard worktrees.contains(where: { directory == $0 || directory.hasPrefix($0 + "/") }) else { return nil }
                    return GitInfo.lookup(directory)?.root
                }
                if processes.contains(socket.listener.pid) || worktree.map(worktrees.contains) == true {
                    candidates.updateValue(worktree, forKey: socket.listener)
                }
            }

            cache = cache.filter { candidates.keys.contains($0.key) }
            let pending = candidates.keys.filter { listener in
                guard let entry = cache[listener] else { return true }
                return entry.url == nil && now.timeIntervalSince(entry.checkedAt) >= 20
            }
            await withTaskGroup(of: (Listener, URL?).self) { group in
                for listener in pending {
                    group.addTask { (listener, await Self.probe(listener)) }
                }

                for await (listener, url) in group {
                    cache[listener] = CacheEntry(url: url, checkedAt: now)
                }
            }

            services = candidates.compactMap { listener, worktree in
                guard let url = cache[listener]?.url else { return nil }
                return Service(pid: listener.pid, worktree: worktree, url: url)
            }.sorted { ($0.url.port ?? 0, $0.url.absoluteString) < ($1.url.port ?? 0, $1.url.absoluteString) }

            serverPIDs = serverPIDs.filter { ProcessStats.path($0) != nil }
                .union(services.map(\.pid))
            lastScan = Date()
            scanning = false
            onUpdate?()
        }
    }

    private nonisolated static func readSockets() -> [Socket] {
        let arguments = ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fptn"]
        guard let output = TabBoardCommand.output("lsof", arguments, timeout: 3),
              let text = String(bytes: output, encoding: .utf8) else { return [] }

        var pid: pid_t?
        var family: Substring?
        var listeners: Set<Listener> = []
        for line in text.split(separator: "\n") {
            let value = line.dropFirst()
            switch line.first {
            case "p":
                pid = pid_t(value)
                family = nil
            case "t":
                family = value
            case "n":
                guard let pid, let separator = value.lastIndex(of: ":"),
                      let port = Int(value[value.index(after: separator)...]),
                      (1...65535).contains(port) else { continue }
                let binding = value[..<separator]
                if binding == "127.0.0.1" || binding == "[::1]" {
                    listeners.insert(Listener(pid: pid, host: String(binding), port: port))
                } else if binding == "*", let family {
                    let host = family == "IPv6" ? "[::1]" : "127.0.0.1"
                    listeners.insert(Listener(pid: pid, host: host, port: port))
                }
            default:
                break
            }
        }

        let ports = Dictionary(grouping: listeners, by: \.port)
        let directories = Dictionary(uniqueKeysWithValues: Set(listeners.map(\.pid)).map { ($0, ProcessStats.cwd($0)) })
        let normalized = Set(listeners.map { listener in
            let owners = Set(ports[listener.port, default: []].map(\.pid))
            guard owners.count == 1 else { return listener }
            return Listener(pid: listener.pid, host: "localhost", port: listener.port)
        })
        return normalized.compactMap { listener in
            guard let executable = ProcessStats.path(listener.pid), !isDesktopTool(executable) else { return nil }
            return Socket(listener: listener, directory: directories[listener.pid] ?? nil)
        }
    }

    private nonisolated static func isDesktopTool(_ executable: String) -> Bool {
        let name = URL(fileURLWithPath: executable).lastPathComponent.lowercased()
        if name.hasPrefix("agent-browser-") { return true }
        switch name {
        case "agent-browser", "agy", "codex", "chrome", "chrome-headless-shell", "chromium":
            return true
        default:
            return executable.contains(".app/Contents/")
        }
    }

    private final class RedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private nonisolated static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 3
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: RedirectDelegate(), delegateQueue: nil)
    }()

    private nonisolated static func probe(_ listener: Listener) async -> URL? {
        for scheme in ["http", "https"] {
            guard let url = URL(string: "\(scheme)://\(listener.host):\(listener.port)") else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "HEAD"
            guard let (_, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse,
                  (200..<400).contains(http.statusCode),
                  http.mimeType == "text/html" || http.mimeType == "application/xhtml+xml" else { continue }
            return url
        }
        return nil
    }
}
