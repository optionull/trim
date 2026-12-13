import Foundation

/// The tasks mise itself lists for a folder (`mise tasks ls --json`): the ones of every config it reads (`mise.toml`,
/// `mise.local.toml`, `.config/mise/config.toml`, the ones above the folder), inline `[tasks]` tables, and file tasks
/// (`mise-tasks/`, `.mise/tasks/`). Reading the files for `[tasks.name]` finds only some of them. Asked of the tool, so
/// the answer is kept until a config file changes.
public enum MiseTasks {
    /// A task as the tool reports it.
    public struct Task: Equatable, Sendable {
        public var name: String
        public var detail: String?
    }

    /// Where mise is found by an app that was not started from a shell (its PATH has little in it).
    static func searchPath() -> String {
        let home = NSHomeDirectory()
        let extra = [
            "/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin", home + "/.local/share/mise/shims", "/usr/bin",
            "/bin",
        ]
        return ([ProcessInfo.processInfo.environment["PATH"] ?? ""] + extra).joined(separator: ":")
    }

    /// Files whose change can change the answer.
    static let configs = [
        "mise.toml", ".mise.toml", "mise.local.toml", ".mise.local.toml", ".config/mise.toml",
        ".config/mise/config.toml",
        "mise/config.toml", ".mise/config.toml",
    ]

    private nonisolated(unsafe) static var cache: [String: (stamp: String, tasks: [Task]?)] = [:]
    private static let lock = NSLock()

    /// The folder's tasks, or nil when mise could not say (not installed, a config it does not trust, too slow): the
    /// caller reads the files then.
    public static func list(in root: String, timeout: TimeInterval = 4) -> [Task]? {
        let stamp = configs.map { file -> String in
            let date = (try? FileManager.default.attributesOfItem(atPath: root + "/" + file))?[.modificationDate]
            return file + "=" + String(describing: date)
        }.joined() + String(describing: (try? FileManager.default.contentsOfDirectory(atPath: root))?.sorted())
        lock.lock()
        if let hit = cache[root], hit.stamp == stamp { lock.unlock(); return hit.tasks }
        lock.unlock()
        let answered = run(in: root, timeout: timeout)
        // A failure is kept too (a mise that is not there is not asked again at every keystroke), until a config
        // changes.
        lock.lock()
        cache[root] = (stamp, answered)
        lock.unlock()
        return answered
    }

    static func run(in root: String, timeout: TimeInterval) -> [Task]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["mise", "-C", root, "tasks", "ls", "--json"]
        process.environment = ProcessInfo.processInfo.environment.merging(["PATH": searchPath()]) { _, new in new }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let finished = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var data = Data()
        DispatchQueue.global().async {
            data = output.fileHandleForReading.readDataToEndOfFile()
            finished.signal()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return nil
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return parse(String(decoding: data, as: UTF8.self))
    }

    /// `mise tasks ls --json`: the folder's own tasks, not global or hidden ones.
    public static func parse(_ json: String) -> [Task]? {
        guard let items = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]
        else { return nil }
        return items.compactMap { item in
            guard let name = item["name"] as? String, !name.isEmpty,
                  item["global"] as? Bool != true, item["hide"] as? Bool != true else { return nil }
            let description = (item["description"] as? String)?.trimmingCharacters(in: .whitespaces)
            return Task(name: name, detail: description?.isEmpty == false ? description : nil)
        }
    }
}
