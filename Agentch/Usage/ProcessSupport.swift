import Foundation

/// Finds command-line tools. Apps launched from Finder get a minimal PATH,
/// so look in the usual install locations as well.
enum CLILocator {
    static func find(_ name: String) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let envPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let candidates = envPaths + [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.bun/bin"
        ]
        for directory in candidates {
            let path = (directory as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }
}

/// Runs work that waits on a child process on a GCD thread. Swift's async tasks share a
/// handful of threads, so blocking one of them while a CLI runs would stall the others.
enum Blocking {
    static func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try work() })
            }
        }
    }
}

/// Talks newline-delimited JSON-RPC to a child process over stdin/stdout.
final class JSONLineProcess {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()

    init(executable: URL, arguments: [String]) {
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
    }

    func start() throws {
        try process.run()
    }

    func send(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(UInt8(ascii: "\n"))
        input.fileHandleForWriting.write(data)
    }

    /// Calls `handler` with each JSON object the process prints until it returns a value.
    /// Terminates the process when done or after `timeout` seconds.
    func read<T>(timeout: TimeInterval, until handler: ([String: Any]) throws -> T?) async throws -> T {
        let watchdog = DispatchWorkItem { [process] in
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer {
            watchdog.cancel()
            if process.isRunning { process.terminate() }
        }

        for try await line in output.fileHandleForReading.bytes.lines {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                continue
            }
            if let result = try handler(object) { return result }
        }
        throw UsageError("The process exited without responding")
    }
}

/// Reads generic passwords through `/usr/bin/security`. CLIs such as Claude Code store
/// their tokens with that tool, so it is already on the item's access list and reading
/// through it avoids a Keychain prompt every time the CLI rewrites the item.
enum KeychainCLI {
    /// Returns nil when there is no item for `service`.
    static func password(service: String, account: String? = nil) throws -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", service] + (account.map { ["-a", $0] } ?? []) + ["-w"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        switch process.terminationStatus {
        case 0: return data
        case 44: return nil
        default: throw UsageError("No Keychain access (\(process.terminationStatus))")
        }
    }
}
