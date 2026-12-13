import Foundation

/// What the tree does to files: make one, rename, duplicate, move to the Trash. Plain functions of paths, so they are
/// tested
/// without a window; the tree asks the person (a name, a yes) and shows the result.
public enum FileOps {
    public struct Failure: Error, LocalizedError, Equatable {
        public var message: String
        public var errorDescription: String? { message }
    }

    /// Why `name` cannot be a new name, or nil. A new item's may hold `/` (`Models/Order.cs` makes the folder too); a
    /// rename's may not.
    public static func problem(with name: String, allowingFolders: Bool) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "A name is needed" }
        if trimmed.hasPrefix("/") { return "Name it relative to the folder, not from the root" }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if !allowingFolders, parts.count > 1 { return "A name cannot hold a /" }
        if parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) {
            return "\(trimmed) is not a name (empty, . or .. in it)"
        }
        if trimmed.contains("\0") || trimmed.contains(":") { return "A name cannot hold a : or a null" }
        return nil
    }

    /// Makes the file (or, with `directory`, the folder) `name` in `folder`, and the folders on the way; returns its
    /// path.
    /// Never replaces what is there.
    @discardableResult
    public static func create(_ name: String, in folder: String, directory: Bool) throws -> String {
        if let why = problem(with: name, allowingFolders: true) { throw Failure(message: why) }
        let clean = name.trimmingCharacters(in: .whitespaces)
        let path = folder + "/" + clean
        if FileManager.default.fileExists(atPath: path) { throw Failure(message: "\(clean) already exists") }
        do {
            if directory {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            } else {
                try FileManager.default.createDirectory(
                    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
                )
                guard FileManager.default.createFile(atPath: path, contents: Data()) else {
                    throw Failure(message: "Could not make \(clean)")
                }
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure(message: error.localizedDescription)
        }
        return path
    }

    /// Gives `path` a new name in the same folder; returns the new path. Never replaces what is there.
    @discardableResult
    public static func rename(_ path: String, to name: String) throws -> String {
        if let why = problem(with: name, allowingFolders: false) { throw Failure(message: why) }
        let clean = name.trimmingCharacters(in: .whitespaces)
        let target = (path as NSString).deletingLastPathComponent + "/" + clean
        if target == path { return path }
        // A change of case only (`a.cs` to `A.cs`) is the same file on a case-insensitive disk: that is allowed.
        if FileManager.default.fileExists(atPath: target), target.lowercased() != path.lowercased() {
            throw Failure(message: "\(clean) already exists")
        }
        do { try FileManager.default.moveItem(atPath: path, toPath: target) } catch {
            throw Failure(message: error.localizedDescription)
        }
        return target
    }

    /// A copy beside it: `Order.cs` becomes `Order copy.cs`, then `Order copy 2.cs`. Returns the copy's path.
    @discardableResult
    public static func duplicate(_ path: String) throws -> String {
        let folder = (path as NSString).deletingLastPathComponent
        let file = (path as NSString).lastPathComponent
        let ext = (file as NSString).pathExtension
        // `.gitignore` has no extension: its whole name is the stem.
        let stem = ext.isEmpty || file.hasPrefix(".") && !file.dropFirst().contains(".")
            ? file : (file as NSString).deletingPathExtension
        let suffix = stem == file ? "" : "." + ext
        var target = "\(folder)/\(stem) copy\(suffix)"
        var number = 2
        while FileManager.default.fileExists(atPath: target) {
            target = "\(folder)/\(stem) copy \(number)\(suffix)"
            number += 1
        }
        do { try FileManager.default.copyItem(atPath: path, toPath: target) } catch {
            throw Failure(message: error.localizedDescription)
        }
        return target
    }

    /// Moves it to the Trash (never deletes it), so it can be got back.
    public static func trash(_ path: String) throws {
        do { try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil) } catch {
            throw Failure(message: error.localizedDescription)
        }
    }

    /// The path as the folder's root says it (`Sources/App/Order.cs`).
    public static func relative(_ path: String, to root: String) -> String {
        if path == root { return "." }
        return path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
    }

    /// Where a new item goes when `path` is under the cursor: inside it when it is a folder, else beside it.
    public static func folder(for path: String, isDirectory: Bool) -> String {
        isDirectory ? path : (path as NSString).deletingLastPathComponent
    }
}
