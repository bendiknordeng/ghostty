import Foundation

enum TabBoardCommand {
    static func output(_ program: String, _ arguments: [String], at root: String? = nil, timeout: TimeInterval = 15) -> Data? {
        let environment = ProcessInfo.processInfo.environment
        let paths = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        guard let binary = (paths + ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/sbin"])
            .map({ URL(fileURLWithPath: $0).appendingPathComponent(program) })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else { return nil }

        let process = Process()
        process.executableURL = binary
        process.arguments = arguments
        process.currentDirectoryURL = root.map { URL(fileURLWithPath: $0, isDirectory: true) }
        process.environment = environment.merging(["GH_PROMPT_DISABLED": "1", "GH_PAGER": "cat"]) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let terminate = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: terminate)

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        terminate.cancel()
        guard process.terminationStatus == 0 else { return nil }
        return data
    }
}
