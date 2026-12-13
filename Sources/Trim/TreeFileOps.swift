import AppKit
import TrimTree

/// What the tree can do to a file or folder, from its keys and its context menu.
enum TreeAction: String, CaseIterable {
    case newFile, newFolder, rename, duplicate, trash, copyRelative, copyAbsolute, reveal

    var title: String {
        switch self {
        case .newFile: "New File…"
        case .newFolder: "New Folder…"
        case .rename: "Rename…"
        case .duplicate: "Duplicate"
        case .trash: "Move to Trash"
        case .copyRelative: "Copy Relative Path"
        case .copyAbsolute: "Copy Absolute Path"
        case .reveal: "Reveal in Finder"
        }
    }

    /// The key in the tree (the menu says it).
    var key: String {
        switch self {
        case .newFile: "a"
        case .newFolder: "A"
        case .rename: "r"
        case .duplicate: "c"
        case .trash: "d"
        case .copyRelative: "y"
        case .copyAbsolute: "Y"
        case .reveal: "R"
        }
    }

    static func forKey(_ key: String) -> TreeAction? { allCases.first { $0.key == key } }
}

/// What changed on disk through the tree, for the editor to follow (its buffers, its tabs).
enum TreeFileEvent: Equatable {
    case created(path: String, isDirectory: Bool)
    case renamed(from: String, to: String)
    case trashed(path: String)
}

extension TreeController {
    /// What to do to the row the keyboard (or a right click) is on; no row means the folder the tree is rooted in.
    func perform(_ action: TreeAction, on node: TreeNode?) {
        guard let root = tree?.root else { return }
        let target = node ?? root
        let rootPath = root.path
        switch action {
        case .newFile, .newFolder:
            let folder = FileOps.folder(for: target.path, isDirectory: target.isDirectory)
            let place = FileOps.relative(folder, to: rootPath)
            let isFolder = action == .newFolder
            guard let name = askName(isFolder ? "New folder in \(place)" : "New file in \(place)", "") else { return }
            attempt {
                let path = try FileOps.create(name, in: folder, directory: isFolder)
                self.refresh(folder: folder, thenShow: path)
                self.onFileOp?(.created(path: path, isDirectory: isFolder))
            }
        case .rename:
            guard target !== root, let name = askName("Rename \(target.name)", target.name),
                  name != target.name else { return }
            attempt {
                let path = try FileOps.rename(target.path, to: name)
                self.refresh(folder: (target.path as NSString).deletingLastPathComponent, thenShow: path)
                self.onFileOp?(.renamed(from: target.path, to: path))
            }
        case .duplicate:
            guard target !== root else { return }
            attempt {
                let path = try FileOps.duplicate(target.path)
                self.refresh(folder: (target.path as NSString).deletingLastPathComponent, thenShow: path)
            }
        case .trash:
            guard target !== root, confirmTrash(target.name, target.isDirectory) else { return }
            attempt {
                try FileOps.trash(target.path)
                self.refresh(folder: (target.path as NSString).deletingLastPathComponent, thenShow: nil)
                self.onFileOp?(.trashed(path: target.path))
            }
        case .copyRelative:
            copyToPasteboard(FileOps.relative(target.path, to: rootPath))
        case .copyAbsolute:
            copyToPasteboard(target.path)
        case .reveal:
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: target.path)])
        }
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func attempt(_ work: () throws -> Void) {
        do { try work() } catch { report(error.localizedDescription) }
    }

    /// The folder read again at once (not when the file watcher says), the folder opened, and the new row chosen.
    private func refresh(folder: String, thenShow path: String?) {
        guard let tree, let node = tree.node(at: folder) ?? (folder == tree.root.path ? tree.root : nil) else { return }
        tree.reload(node)
        show(node)
        if node !== tree.root { outline.expandItem(node) }
        if let path { reveal(path) }
        refreshGit()
    }

    /// The right-click menu of a row (or of the empty space: the folder the tree is on).
    func menu(for node: TreeNode?) -> NSMenu {
        let menu = NSMenu()
        for action in TreeAction.allCases {
            if action == .rename || action == .copyRelative { menu.addItem(.separator()) }
            if node == nil, [.rename, .duplicate, .trash].contains(action) { continue }
            let item = NSMenuItem(title: action.title, action: #selector(menuChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = [action.rawValue, node?.path ?? ""]
            item.toolTip = "Key: " + action.key
            menu.addItem(item)
        }
        return menu
    }

    @objc private func menuChosen(_ item: NSMenuItem) {
        guard let pair = item.representedObject as? [String], pair.count == 2,
              let action = TreeAction(rawValue: pair[0])
        else { return }
        perform(action, on: pair[1].isEmpty ? nil : tree?.node(at: pair[1]))
    }
}

/// The questions the tree asks, as the window asks them: a name in a small dialog, a yes before the Trash. The check
/// puts its
/// own in their place.
@MainActor
enum TreeDialogs {
    static func askName(_ prompt: String, _ initial: String) -> String? {
        let alert = NSAlert()
        alert.messageText = prompt
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = initial
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    static func confirmTrash(_ name: String, _ isDirectory: Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Move \(name) to the Trash?"
        alert.informativeText = isDirectory ? "The folder and everything in it." : "You can get it back from the Trash."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func report(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.alertStyle = .warning
        alert.runModal()
    }
}

extension TrimWindowController {
    /// The tree made, renamed or trashed something: a new file is opened, and nvim's buffers of what moved follow it.
    func treeChangedFile(_ event: TreeFileEvent) {
        switch event {
        case let .created(path, isDirectory):
            if !isDirectory { open(file: path, toEditor: true) }
        case let .renamed(old, new):
            Task { _ = try? await session.channel.lua(
                "require('trim.fileops').renamed(...)",
                args: [.string(old), .string(new)]
            ) }
        case let .trashed(path):
            Task { _ = try? await session.channel.lua("require('trim.fileops').removed(...)", args: [.string(path)]) }
        }
    }
}
