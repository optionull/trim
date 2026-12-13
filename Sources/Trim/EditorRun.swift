import Foundation
import TrimRun

extension TrimWindowController {
    /// A command the editor asks to run in the Run pane (`{title, command, directory, kind}` from nvim: the test under
    /// the
    /// cursor, say). It runs as any entry of the list does; nothing runs unless the person asked with a key.
    func editorRun(_ payload: String) {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let title = object["title"] as? String, let command = object["command"] as? String else { return }
        let kind = (object["kind"] as? String).flatMap(RunEntry.Kind.init(rawValue:)) ?? .task
        runInRunPane(RunEntry(
            title: title, source: "dotnet", kind: kind, command: command,
            directory: object["directory"] as? String ?? workspace, origin: "the editor"
        ))
    }
}
