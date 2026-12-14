import AppKit
import MessagePack
import TrimWorkspaces

/// What a row of "jump to anything" is: a file, a symbol a language server knows, or a line of text.
enum AnythingKind: String {
    case file, symbol, text

    /// The glyph before a symbol or a line (a file has its own icon).
    static func glyph(symbol kind: String) -> String {
        switch kind {
        case "Class", "Struct", "Interface", "Enum": "\u{EB5B}"
        case "Method", "Function", "Constructor": "\u{EA8C}"
        case "Property", "Field", "Variable", "Constant": "\u{EB5F}"
        case "Namespace", "Module", "Package": "\u{EA8B}"
        default: "\u{EA8F}"
        }
    }
}

/// A symbol as nvim's language servers answered `workspace/symbol`.
struct AnythingSymbol: Equatable {
    var name: String
    var kind: String
    var container: String
    var path: String
    var line: Int
}

extension TrimWindowController {
    /// The rows: files whose names match (first), then symbols, then lines of text, each of a kind shown by its icon
    /// and its
    /// quiet text at the right. `id` says what Return does: `file\tpath`, `symbol\tpath\tline`, `text\tpath\tline`.
    static func anythingItems(
        files: [String], symbols: [AnythingSymbol], hits: [FileIndex.Hit], root: String
    ) -> [PickerItem] {
        func relative(_ path: String) -> String {
            path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
        }
        var items: [PickerItem] = files.map { path in
            let name = (path as NSString).lastPathComponent
            return PickerItem(
                id: "file\t\(path)", title: name, detail: (path as NSString).deletingLastPathComponent, file: name
            )
        }
        items += symbols.map { symbol in
            let place = relative(symbol.path) + ":\(symbol.line)"
            return PickerItem(
                id: "symbol\t\(symbol.path)\t\(symbol.line)", title: symbol.name,
                detail: (symbol.container.isEmpty ? symbol.kind : symbol.kind + " in " + symbol.container) + "  " +
                    place,
                glyph: AnythingKind.glyph(symbol: symbol.kind)
            )
        }
        items += hits.map { hit in
            PickerItem(
                id: "text\t\(root)/\(hit.path)\t\(hit.line)", title: hit.text, detail: "\(hit.path):\(hit.line)",
                glyph: "\u{F002}"
            )
        }
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }

    /// `g.`: one list for a file, a symbol or a line of text, as you type. Files by name at once, the symbols the
    /// servers know
    /// and (from three letters) the lines that hold it after a short pause.
    func findAnything() {
        guard listPicker == nil else { return }
        let root = workspace
        var files: [String] = []
        var pending: Task<Void, Never>?
        showList(
            title: "Jump to anything", items: [], current: nil,
            onChoose: { [weak self] item in
                let parts = item.id.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard parts.count >= 2 else { return }
                let path = parts[0] == "file" ? root + "/" + parts[1] : parts[1]
                self?.open(file: path, toEditor: true, line: parts.count > 2 ? Int(parts[2]) : nil)
            },
            onCancel: { pending?.cancel() },
            configure: { [weak self] picker in
                picker.liveQuery = true
                picker.onQuery = { [weak self] query in
                    pending?.cancel()
                    pending = Task { @MainActor [weak picker, weak self] in
                        guard let self else { return }
                        let snapshot = files
                        let ranked = await Task.detached { Array(FileIndex.rank(query, in: snapshot).prefix(10)) }.value
                        guard !Task.isCancelled else { return }
                        picker?.set(Self.anythingItems(files: ranked, symbols: [], hits: [], root: root), current: nil)
                        guard !query.isEmpty else { return }
                        try? await Task.sleep(for: .milliseconds(150))
                        guard !Task.isCancelled else { return }
                        async let symbols = workspaceSymbols(query)
                        async let hits = query.count >= 3 ? FileIndex.grep(query, in: root, limit: 15) : []
                        let (found, lines) = await (symbols, hits)
                        guard !Task.isCancelled else { return }
                        picker?.set(
                            Self.anythingItems(files: ranked, symbols: found, hits: lines, root: root), current: nil
                        )
                    }
                }
                Task { @MainActor [weak picker] in
                    files = await FileIndex.files(in: root)
                    if let picker, picker.all.isEmpty {
                        let first = Array(FileIndex.rank(picker.filter ?? "", in: files).prefix(10))
                        picker.set(Self.anythingItems(files: first, symbols: [], hits: [], root: root), current: nil)
                    }
                    _ = self
                }
            }
        )
    }

    /// The symbols nvim's language servers know by `query`.
    func workspaceSymbols(_ query: String) async -> [AnythingSymbol] {
        guard let reply = try? await session.channel.lua(
            "return require('trim.jump').symbols(...)", args: [.string(query)]
        ), let list = reply.arrayValue else { return [] }
        return list.compactMap { entry in
            guard let map = entry.dictionaryValue, let name = map[.string("name")]?.stringValue,
                  let path = map[.string("path")]?.stringValue else { return nil }
            return AnythingSymbol(
                name: name, kind: map[.string("kind")]?.stringValue ?? "Symbol",
                container: map[.string("container")]?.stringValue ?? "", path: path,
                line: map[.string("line")]?.int64Value.map(Int.init) ?? 1
            )
        }
    }
}
