---
navigation_title: "Keys"
description: "Trim's shortcuts and leader keys."
---

# Keys

## Shortcuts

| Key | What it does |
|---|---|
| ⌘P | Find a file. |
| ⇧⌘F | Find text in files. |
| ⌘⇧O | Switch workspace. |
| ⌘B | Hide or show the file tree. |
| ⇧⌘E | Go into the file tree. |
| ⌥⌘F | Filter the tree. |
| ⌥⌘E | The list of open files. |
| ⌃⇥, ⌃⇧⇥ | Next and previous tab. |
| ⌘W | Close the current tab. |
| ⌥⌘T | Colour scheme. |
| F5 | Run. |
| ⇧⌘B | Build. |
| ⇧⌘R | Choose what to run. |
| ⌘J, ⇧⌘J | Go into the run pane and back; close it. |
| ⇧⌘M | Problems. |
| ⌃⌘W | Walkthroughs. |
| ⌘+, ⌘-, ⌘0 | Font size. |
| ⌘, | Settings. |

## The leader (`\` by default)

Each is bound only where your config has nothing there.

| Key | What it does |
|---|---|
| `<leader>e`, `<C-w>e` | Toggle the file tree, go into it. |
| `<leader>E` | Filter the tree. |
| `<leader>w` | Workspace switcher (also `<leader>fw`). |
| `<leader>t`, `<leader>o` | List of open files. |
| `<leader>c` | Colour scheme. |
| `<leader>F` | Font. |
| `<leader>P` | Packages. |
| `<leader>W` | Walkthroughs. |
| `<leader>ff`, `<leader>fg`, `gF`, `gG` | Find files, find text. |
| `g.` | Jump to anything: files, symbols (classes, methods) and lines of text in one list. |
| `gT` | The tests of the project (C#), to jump to one. |
| `<leader>rr`, `rb`, `rp`, `rt`, `rx`, `rq` | Run, build, choose, terminal, close, problems. |
| `<leader>ls`, `lS`, `la`, `lr`, `lf`, `ld`, `ll`, `lR` | Symbols, workspace symbols, actions, rename, format, diagnostics, restart servers. |

In normal mode with a language server: `gd`, `gy`, `gr`, `gI` (definition, type, usages, implementations), `gs` and `gS` (symbols of the file, of the workspace), `K`. In insert mode: Tab, Shift-Tab, Enter, Ctrl-Space,
Ctrl-S, Alt-Down and Alt-Up (see [Completion](../code/completion.md)).
