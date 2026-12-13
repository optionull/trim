---
navigation_title: "C#"
description: "What Trim does for C# and .NET with Roslyn, the settings, and running tests from the editor."
---

# C# and .NET

C# is served by [Roslyn's language server](language-servers.md), which Trim installs as a .NET tool (the **.NET SDK must be
installed**) and starts on the solution (`.slnx`, `.sln`) or project it finds. Everything below works on the whole solution, not
only the files that are open.

## What you get

| | |
|---|---|
| `gd` `gy` `gI` `gr` | Definition, type, implementations, usages. A framework type goes to its decompiled source. |
| `K` | Hover, with the XML documentation. Signatures show as you type `(` and `,`. |
| Completion | Types of namespaces you have not imported are offered, and taking one adds the `using`. Overrides write the whole method. |
| Alt+Enter, ⌘., `<leader>la` | Code actions and refactorings. Some have choices under them (Introduce local, Suppress or configure) and **Fix All** asks where (the file, the project, the solution); both are asked in Trim's own list. |
| `<leader>lr`, `<leader>lf` | Rename across the solution, format. |
| `<leader>ls`, `<leader>lS` | Symbols of the file, of the solution (framework types too). |
| `<leader>lh` | Inlay hints (parameter names, inferred types) on or off. |
| `<leader>lc`, `<leader>lL` | Code lens on or off (how many references each declaration has), and the lens on this line followed: its references in Trim's list. |

Diagnostics (errors, warnings, analyzers) come for every file of the solution into the [problems](problems.md) list and the
tree's marks.

## Running tests

On a C# file, with the cursor in the code:

| Key | Runs |
|---|---|
| `<leader>rn` | The test under the cursor; outside a test, its class; outside a class, the tests of the file. |
| `<leader>rc` | The tests of the class (and the classes nested in it). |
| `<leader>rf` | The tests of the file. |
| `<leader>ra` | All the tests of the project. |
| `<leader>rl` | The last again. |

The test is found in the syntax tree (an `[Fact]`, `[Theory]`, `[Test]`, `[TestCase]`, `[TestMethod]`…), the project is the nearest
`.csproj` above the file, and the command comes from its packages: `dotnet test --filter` for xUnit, NUnit and MSTest, and
`dotnet run --project … -- --treenode-filter` for TUnit. It runs in the [Run pane](run-and-build.md) like anything else there; nothing runs
unless you press the key.

## Settings

```toml
[csharp]
inlay_hints = false   # show the hints from the start (the key `<leader>lh` toggles them)
code_lens = false     # show the lens from the start (`<leader>lc`)
auto_import = true    # offer types of namespaces that are not imported yet
```

## Not there

No debugger and no hot reload (run `dotnet watch` in the terminal pane). Formatting is on request, not on save; a tool such as
[curb](https://github.com/nullean/curb) that formats on build keeps the files tidy. Razor is served by the same server, but is
not checked here.
